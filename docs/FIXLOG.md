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
