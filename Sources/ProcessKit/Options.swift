import Foundation
import os

extension Shell {
    /// Everything about how a command runs besides its tool and arguments.
    public struct Options: Sendable {
        /// The folder the command starts in. Nil: the app's current folder.
        public var directory: URL?
        /// Variables added to the environment, replacing those with the same name.
        public var environment: [String: String]
        /// False starts the command with `environment` alone.
        public var inheritsEnvironment: Bool
        public var input: Input
        public var stdout: Destination
        /// `.merged` sends it into stdout's pipe or file.
        public var stderr: Destination
        /// Past it, the command is stopped and `run` throws `ShellError.timedOut`.
        public var timeout: Duration?
        /// How long a stopped command gets to end after SIGTERM before SIGKILL.
        public var gracePeriod: Duration
        /// The most stdout bytes kept. Past it, the command is stopped and the output is marked `truncated`.
        /// stderr is bounded by it too, but differently: only its last `outputLimit` bytes are kept (where a
        /// tool's error is), and a long stderr never stops the command.
        public var outputLimit: Int?
        /// Keeps only the last this many bytes of stdout and of stderr, without stopping the command: for a
        /// program that runs for hours (a game, an emulator, a server) whose output is read with `onLine`
        /// and only the end of which is wanted in a report. Kept in a ring, so a long run costs no copying.
        /// With `outputLimit` too, `keepsLast` decides for stdout: it is never stopped or `truncated`.
        public var keepsLast: Int?
        /// A way to stop the command from code that has no task to cancel (`runSync`).
        public var cancel: CancelFlag?
        /// Starts the command as its own responsible process, the way Terminal does: macOS then judges its
        /// network access (Local Network privacy) on its own instead of the app's, so a rebuild of the app
        /// doesn't need permission again. For ssh and the like.
        public var disclaimsResponsibility: Bool
        /// Called with each raw chunk of stdout as it arrives (and of stderr when it is `.merged`), on a
        /// thread of the command's own. Useful for progress streams that redraw with `\b` backspaces rather
        /// than line breaks (like `7zz -bsp1`).
        public var onChunk: (@Sendable (Data) -> Void)?
        /// Called with each line of stdout as it comes (and of stderr when it is `.merged`), on a thread of
        /// the command's own. Lines end at \n, \r\n or a lone \r (progress lines); the ending is left out.
        public var onLine: (@Sendable (String) -> Void)?
        /// Called with each raw chunk of stderr as it arrives (when stderr is `.capture`), on a thread of
        /// the command's own. Not called when stderr is `.merged` (it goes to `onChunk` then).
        public var onStderrChunk: (@Sendable (Data) -> Void)?
        /// Called with each line of stderr as it comes (when stderr is `.capture`), on a thread of the
        /// command's own. Uses `lineBreaks` and `maxLineLength`. Not called when stderr is `.merged`
        /// (it goes to `onLine` then).
        public var onStderrLine: (@Sendable (String) -> Void)?
        /// Where `onLine`, `onStderrLine` and `Shell.lines` end a line: `.any` (\n, \r\n or a lone \r) or
        /// `.newline` (\n or \r\n only, for output whose \r belongs inside a line, like Docker's or brew's
        /// progress).
        public var lineBreaks: LineBreaks
        /// The longest line `onLine`, `onStderrLine` and `Shell.lines` give, in bytes (1 MB by default): a
        /// longer one (a program that never writes a line break) comes in pieces of at most this length, cut
        /// between characters. Nil: no limit, and a line with no break is held in memory whole.
        public var maxLineLength: Int?
        /// `Shell.lines` only: how many lines may wait for the loop to take them. When it falls that far
        /// behind, the command's stdout isn't read until it catches up, so the command waits instead of the
        /// lines filling memory.
        public var maxBufferedLines: Int
        /// Cancelling the task (or `cancel`) still stops the command, but `run` and `runSync` return its
        /// output, with `cancelled` set and the signal that ended it, instead of throwing `CancellationError`.
        public var returnsOutputWhenCancelled: Bool
        /// With stderr `.file(url)`: once the command ends, the end of that file (64 KB at most) is read back
        /// into `Output.stderr`, so `message` and `ShellError.failed` carry it. For `ssh -f`, whose
        /// background master keeps a pipe open.
        public var readsBackStderr: Bool

        public init(
            directory: URL? = nil,
            environment: [String: String] = [:],
            inheritsEnvironment: Bool = true,
            input: Input = .none,
            stdout: Destination = .capture,
            stderr: Destination = .capture,
            timeout: Duration? = nil,
            gracePeriod: Duration = .seconds(3),
            outputLimit: Int? = nil,
            keepsLast: Int? = nil,
            cancel: CancelFlag? = nil,
            disclaimsResponsibility: Bool = false,
            onChunk: (@Sendable (Data) -> Void)? = nil,
            onLine: (@Sendable (String) -> Void)? = nil,
            onStderrChunk: (@Sendable (Data) -> Void)? = nil,
            onStderrLine: (@Sendable (String) -> Void)? = nil,
            lineBreaks: LineBreaks = .any,
            returnsOutputWhenCancelled: Bool = false,
            readsBackStderr: Bool = false,
            maxLineLength: Int? = 1 << 20,
            maxBufferedLines: Int = 1000
        ) {
            self.directory = directory
            self.environment = environment
            self.inheritsEnvironment = inheritsEnvironment
            self.input = input
            self.stdout = stdout
            self.stderr = stderr
            self.timeout = timeout
            self.gracePeriod = gracePeriod
            self.outputLimit = outputLimit
            self.keepsLast = keepsLast
            self.cancel = cancel
            self.disclaimsResponsibility = disclaimsResponsibility
            self.onChunk = onChunk
            self.onLine = onLine
            self.onStderrChunk = onStderrChunk
            self.onStderrLine = onStderrLine
            self.lineBreaks = lineBreaks
            self.returnsOutputWhenCancelled = returnsOutputWhenCancelled
            self.readsBackStderr = readsBackStderr
            self.maxLineLength = maxLineLength
            self.maxBufferedLines = maxBufferedLines
        }
    }

    /// Where a line of output ends.
    public enum LineBreaks: Sendable, Equatable {
        /// \n, \r\n or a lone \r (FFmpeg's and curl's progress lines each become a line).
        case any
        /// \n or \r\n only: a lone \r stays in the line's text.
        case newline
    }

    /// What the command reads.
    public enum Input: Sendable, Equatable {
        /// /dev/null: a command that asks a question gets end of file instead of waiting forever.
        case none
        /// These bytes, then end of file. Written while the output is read, so neither side can block.
        case data(Data)
        case file(URL)
        /// A pipe held open until the command ends or is stopped, when it is closed first. For ssh: the
        /// remote side sees its channel close and ends too. With `Shell.start`, `write(_:)` sends input
        /// while the command runs.
        case open
    }

    /// Where stdout or stderr goes.
    public enum Destination: Sendable, Equatable {
        /// Kept in `Output.stdout` or `Output.stderr`.
        case capture
        /// /dev/null.
        case discard
        /// Written to a file, created or emptied first. Nothing is held in memory. The same file for stdout
        /// and stderr is opened once and shared, as `.merged` would.
        case file(URL)
        /// stderr only: the same pipe or file as stdout. Passing `.merged` as `stdout` throws
        /// `ShellError.couldNotStart(_, code: EINVAL)`.
        case merged
    }

    /// Stops a command from any thread. One flag can stop several commands.
    public final class CancelFlag: Sendable {
        private struct State {
            var cancelled = false
            var nextToken: UInt64 = 1
            var wakeups: [UInt64: @Sendable () -> Void] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        public init() {}

        public func cancel() {
            let wakeups = state.withLock { state -> [@Sendable () -> Void] in
                state.cancelled = true
                let list = Array(state.wakeups.values)
                state.wakeups.removeAll()
                return list
            }
            for wake in wakeups { wake() }
        }

        public var isCancelled: Bool { state.withLock { $0.cancelled } }

        func addWakeup(_ wake: @escaping @Sendable () -> Void) -> UInt64 {
            let (token, alreadyCancelled) = state.withLock { state -> (UInt64, Bool) in
                if state.cancelled { return (0, true) }
                let token = state.nextToken
                state.nextToken &+= 1
                state.wakeups[token] = wake
                return (token, false)
            }
            if alreadyCancelled { wake() }
            return token
        }

        func removeWakeup(_ token: UInt64) {
            guard token != 0 else { return }
            state.withLock { _ = $0.wakeups.removeValue(forKey: token) }
        }
    }
}
