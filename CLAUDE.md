# ProcessKit

How my Mac apps run a command: stdout and stderr read together, stdin closed unless given, a timeout, and a stop
that reaches the whole process group. Shared by the apps that start tools (RenChan, Kamiro, Starseed, the
launchers, Tadpole, Attic, SiliconScope, Porthole, Outpost) and by ArchiveKit. A change here reaches every app at
its next package update, so keep the API stable and additive.

Shared rules for how every project is laid out and named:
@~/.claude/project-layout.md

## Layout

- `Sources/ProcessKit/` Foundation and Darwin only, macOS only:
  - `Shell.swift`: `run`, `runSync`, `lines`, `locate`, `standardFolders`, `standardPATH`.
  - `Homebrew.swift`: `homebrewPrefixes`, `brewExecutable`, `locateInHomebrew`.
  - `RunningCommand.swift`: `start`, `InputError`, and `RunningCommand` (`pid`, `isRunning`, `stop`, `write`, `closeInput`, `wait`, `wait(stoppingOnCancel:)`, `onEnd`).
  - `Options.swift`: `Shell.Options`, `Input`, `Destination`, `LineBreaks`, `CancelFlag`.
  - `Output.swift`: `Shell.Output` and `ShellError`.
  - `Spawn.swift`: `posix_spawn`, file actions, `sameFile`, `Descriptors`.
  - `WatchLoop.swift`: the `kqueue` loop that reads stdout/stderr, writes stdin, and watches exit, timeout and stop with 0 Hz idle wakeups.
  - `ProcessList.swift`: `pids`, `path(of:)`, `snapshot`, `process`, `isAlive`: the processes other programs started.
  - `LineSplitter.swift`: lines at \n, \r\n and a lone \r (or \n and \r\n only), each byte looked at once,
    lines past `maxLineLength` cut between characters.
  - `TailBuffer.swift`: the ring that keeps the end of a stream (`keepsLast`, stderr under `outputLimit`,
    stderr for `lines`).
  - `LineQueue.swift`: the bounded queue behind `Shell.lines`; when full, `WatchLoop` pauses reading stdout.
- `docs/FIXLOG.md`: every bug fixed, with the rule it teaches. Read it before changing the loop.
- `Tests/ProcessKitTests/` Swift Testing, with real commands (/bin/sh, cat, yes, head).

## Rules

- Everything is safe from any thread and does no I/O on the main thread by itself. `run` and `lines` wait on a
  thread of their own; `runSync` blocks its caller.
- Never read one pipe to its end before the other: everything goes through the poll() loop.
- Every descriptor ProcessKit opens is close-on-exec and has no SIGPIPE; the child gets only fds 0, 1 and 2.
  macOS has no pipe2, so a pipe is inheritable between pipe() and fcntl(): safe for ProcessKit's spawns and
  Foundation's `Process`, not for code that forks by itself. See `Descriptors.pipe`.
- Every buffer that grows with a command's output has a bound (`outputLimit`, `keepsLast`, `maxLineLength`,
  `maxBufferedLines`, the 64 KB stderr tail of `lines`). Never report success for a status that couldn't be read.
- Bugs go through the fix-bug skill: failing test first, then the fix, then a `docs/FIXLOG.md` entry.
- Temp files in tests only under `FileManager.default.temporaryDirectory`.
- Add a test for every change. `swift build && swift test` pass with no warnings, then CI on macOS.
- Release: tag `x.y.z` and push the tag; apps use `from:`.

## Git

Commit after each working change, with a message that says what an app can now do.
