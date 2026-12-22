# Fix log

## 2026-12-09 Shell.lines held every unread line in memory

Symptom: a loop over `Shell.lines` that did slow work per line (UI updates, a database write) while the command
printed fast grew the app's memory by the whole output.
Cause: the `AsyncThrowingStream` used the default unbounded buffer, and the command's thread read stdout as fast as
the command wrote it.
Fix: `Shell.lines` now pulls from a `LineQueue` of at most `Options.maxBufferedLines` (1000) lines; while it is
full, `Execution` leaves stdout unread (`pausesStdout`), so the pipe fills and the command waits. stderr, the
timeout and a stop are still watched.
Rule: A stream fed by another program pushes back on that program when its reader is behind; never buffer without
a bound.

## 2026-12-09 A long line without a break made line reading slow and unbounded

Symptom: a tool printing megabytes with no line break (a progress bar redrawn with \b, a binary dump) to a run
with `onLine` or `Shell.lines` used more and more CPU, and the pending line grew without limit.
Cause: `LineSplitter.feed` scanned the whole pending buffer again on every 64 KB read (O(n²)) and had no cap.
Fix: `LineSplitter` remembers how far it looked and compacts only when the given lines are most of the buffer;
`Options.maxLineLength` (1 MB by default) gives a longer line in pieces cut between characters.
Rule: A parser fed in chunks keeps its position between chunks and bounds what it holds for one item.

## 2026-12-09 Shell.lines gave no line with stdout sent to a file

Symptom: `Shell.lines(tool, options: Options(stdout: .file(log)))` (or `.discard`) finished at once with no line,
as if the command had printed nothing.
Cause: `lines` reads stdout's pipe, and a file or /dev/null destination means there is no pipe.
Fix: `Shell.lines` throws `ShellError.couldNotStart(tool, code: EINVAL)` before starting the command.
Rule: Refuse an option combination that can only produce a silent empty result; never return "nothing" for "can't".

## 2026-12-09 stdout and stderr to the same file overwrote each other

Symptom: `Options(stdout: .file(log), stderr: .file(log))` left a log where error lines had overwritten the start
of the output instead of falling between its lines.
Cause: the file was opened twice with O_TRUNC; each descriptor wrote from its own offset, starting at 0.
Fix: `Execution.spawn` sees the same file (`sameFile`, through `.` and symbolic links) and dups stdout onto stderr.
Rule: One file written by two streams is opened once and shared (or opened with O_APPEND), never opened twice.

## 2026-12-09 outputLimit let stderr grow without bound

Symptom: a tool run with `outputLimit: 8 << 20` that wrote hundreds of megabytes of warnings to stderr kept them
all in memory; the limit only stopped a long stdout.
Cause: `handleStderr` appended every chunk; only `keepsLast` and `lines` trimmed it.
Fix: with `outputLimit`, `handleStderr` keeps only stderr's last `outputLimit` bytes, without stopping the command.
Rule: A limit meant to bound memory must cover every buffer that grows with the command's output, and keep the end
of an error stream, where the message is.

## 2026-12-09 A command reaped by other code counted as a success

Symptom: when other code in the app reaped the child first (its own `waitpid(-1)`, or SIGCHLD set to
`SIG_IGN`), `run` returned `status 0` and `check()` passed, whatever the command really did.
Cause: `waitpid` returning -1 with ECHILD was taken as "ended" and its status set to 0.
Fix: `Execution.watch` marks the output `statusUnknown` (new, additive) with `status` -1, so `succeeded` is false
and `ShellError.failed` says the status was taken by other code.
Rule: When a status can't be read, report it as unknown; never fill in the value that means success.

## 2026-12-09 ./configure not found though the folder was given

Symptom: `Shell.run("./configure", in: source)` threw `ShellError.notFound("./configure")` unless the app's own
current folder happened to hold a `configure`.
Cause: `locate` resolved a relative path against the app's current folder; `options.directory` only reached
posix_spawn's chdir, after the lookup.
Fix: `Shell.locate(_:path:in:)` takes the folder, and `Execution.spawn` passes `options.directory`.
Rule: Resolve a relative program path against the folder the program will run in, never the app's own folder.

## 2026-12-22 Watch loop spammed SIGKILL, missed outputLimit cutoff, and polled at 20 Hz

Symptom: a process ignoring SIGTERM received SIGKILL on every poll iteration; a process past `outputLimit` still
delivered up to ~1 MB of extra chunks to `onChunk`/`onLine`; idle commands woke the thread every 50 ms.
Cause: `killAt` was never cleared after firing SIGKILL; `drain` kept reading up to 16 chunks after `truncated`
became true; the loop used `poll()` + `usleep()` instead of `kqueue`.
Fix: replaced the loop with `kqueue` (`WatchLoop.swift`: `EVFILT_PROC`/`NOTE_EXIT` with `ESRCH` handling,
`EVFILT_READ`, `EVFILT_WRITE`, `EVFILT_USER`, exact `timespec`), cleared `killAt = nil` after SIGKILL, sliced
and stopped stdout immediately when `truncated` becomes true, and avoided per-read `Data` copies.
Rule: Clear one-shot deadlines once fired, break out of read loops immediately on truncation, and wait on kernel
events instead of polling.

## 2026-12-22 LineQueue drained buffered lines after cancel and retained consumed strings

Symptom: cancelling a `Shell.lines` task still yielded up to 1,000 buffered lines, and large consumed lines stayed
in memory until the array compacted at 1,024 entries.
Cause: `LineQueue.next()` drained `state.lines` before checking cancellation and incremented `state.first` without
clearing the consumed slot.
Fix: `LineQueue.cancel()` clears buffered lines and returns `nil` immediately; `next()` clears each consumed slot
to `""` on dequeue.
Rule: A bounded queue clears consumed slots immediately and discards unread items on cancellation.

## 2026-12-22 LineSplitter.finish stripped lone \r in .newline mode

Symptom: in `.newline` mode, output ending in `\r` at EOF lost its trailing carriage return.
Cause: `LineSplitter.finish()` unconditionally stripped a trailing `0x0D` even when `splitsAtCarriageReturn` was
false.
Fix: only strip trailing `0x0D` in `finish()` when `splitsAtCarriageReturn` is true.
Rule: EOF flushing must apply the exact same delimiter rules as streaming reads.

## 2026-12-22 Clean environment leaked host PATH and missing directory truncated output files

Symptom: `inheritsEnvironment: false` without `PATH` still resolved bare tool names from the host `PATH` and
`standardFolders`; a missing `options.directory` truncated existing `.file` stdout/stderr destinations before
`posix_spawn` failed; case-different or hard-linked `.file` paths on APFS were opened twice with `O_TRUNC`.
Cause: `Shell.locate` always fell back to host `PATH` + `standardFolders`; `addchdir_np` was registered after
`addopen`; `sameFile` only compared raw standardized paths.
Fix: skip host `PATH` and `standardFolders` when `inheritsEnvironment == false`; register `addchdir_np` before
`addopen`; compare files with `.fileResourceIdentifierKey` and volume case-sensitivity in `sameFile`; reject
`stdout: .merged` with `EINVAL`.
Rule: Validate and order spawn actions so failures never mutate output files, and never leak host environment into
an isolated run.

## 2026-12-22 ProcessList truncated large pid lists and swallowed empty argv[0]

Symptom: `ProcessList.pids()` could truncate if processes spawned before the second call; `process(_:)` could fail
with `ENOMEM` mid-exec; an empty `argv[0]` was dropped as padding, pulling the first environment variable into
`arguments`.
Cause: `pids()` didn't retry when the buffer filled; `process(_:)` didn't retry on `ENOMEM`; `parse(_:)` dropped
all NUL bytes after `exec_path` instead of advancing to XNU's 8-byte alignment boundary.
Fix: retry `pids()` with doubled capacity when full, retry `process(_:)` once on `ENOMEM`, and advance past
`exec_path + NUL` to the pointer-sized alignment boundary.
Rule: Parse kernel buffers according to their exact alignment layout rather than skipping runs of NUL bytes.
