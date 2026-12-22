import Foundation

/// One safe way to run a command: stdout and stderr read together so a big output never blocks,
/// stdin from /dev/null unless given, a timeout, and a stop that reaches the whole process group
/// (SIGTERM, then SIGKILL after a grace period) when the task is cancelled.
///
/// `run` returns whatever the exit status; call `check()` on the output to throw on failure:
///
///     let listing = try await Shell.run("/usr/bin/zipinfo", ["-1", zip.path]).check().text
public enum Shell {
    /// Where Homebrew (Apple silicon, then Intel) and MacPorts put programs. An app started from the
    /// Dock has none of them in its PATH, so a bare name is also looked for here.
    public static let standardFolders: [URL] = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// A PATH with Homebrew's and MacPorts' folders, for a command that starts other tools by name:
    /// `environment: ["PATH": Shell.standardPATH]`.
    public static let standardPATH = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    // MARK: Running

    /// Runs `tool` (a full path, or a bare name looked up in PATH and `standardFolders`) and waits for it
    /// without blocking a thread of Swift's. Returns whatever the exit status; `check()` throws on failure.
    /// Cancelling the task stops the command and throws `CancellationError` (or returns its output with
    /// `returnsOutputWhenCancelled`).
    /// - Parameters:
    ///   - directory: the folder it starts in.
    ///   - environment: variables added to the app's environment.
    ///   - input: bytes for its stdin; nil gives it /dev/null.
    ///   - timeout: past it, the command is stopped and this throws `ShellError.timedOut`.
    public static func run(
        _ tool: String, _ arguments: [String] = [],
        in directory: URL? = nil, environment: [String: String] = [:],
        input: Data? = nil, timeout: Duration? = nil
    ) async throws -> Output {
        try await run(tool, arguments, options: Options(directory: directory, environment: environment,
                                                        input: input.map { .data($0) } ?? .none, timeout: timeout))
    }

    /// `run` with every option.
    public static func run(_ tool: String, _ arguments: [String] = [], options: Options) async throws -> Output {
        try Task.checkCancellation()
        let stop = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Output, any Error>) in
                // A thread of its own: the command may run for minutes, and Swift's threads are few.
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        try Execution(tool: tool, arguments: arguments, options: options, stop: stop).run()
                    })
                }
            }
        } onCancel: {
            stop.cancel()
        }
    }

    /// Runs the command on the calling thread and waits for it. For code that isn't async; never on the
    /// main thread for anything slow. `options.cancel` stops it from another thread (it then throws
    /// `CancellationError`).
    public static func runSync(
        _ tool: String, _ arguments: [String] = [],
        in directory: URL? = nil, environment: [String: String] = [:],
        input: Data? = nil, timeout: Duration? = nil
    ) throws -> Output {
        try runSync(tool, arguments, options: Options(directory: directory, environment: environment,
                                                      input: input.map { .data($0) } ?? .none, timeout: timeout))
    }

    /// `runSync` with every option.
    public static func runSync(_ tool: String, _ arguments: [String] = [], options: Options) throws -> Output {
        try Execution(tool: tool, arguments: arguments, options: options, stop: CancelFlag()).run()
    }

    /// The command's stdout, line by line as it comes, for a long-running command (a log that follows,
    /// a progress). Ending the loop early or cancelling its task stops the command. The stream finishes
    /// when the command ends well, and throws `ShellError.failed` when it ends with another status
    /// (the error carries the end of stderr, unless stderr is `.merged`). stdout isn't kept in memory.
    /// stdout must be `.capture` (the default): with `.discard` or `.file` there would be no line to give, so
    /// the stream throws `ShellError.couldNotStart(tool, code: EINVAL)` and nothing runs.
    ///
    /// Memory stays bounded: at most `options.maxBufferedLines` lines wait for the loop (1000 by default).
    /// When the loop falls that far behind, stdout isn't read until it catches up, so the command's pipe fills
    /// and the command itself waits; stderr, the timeout and a stop are still watched meanwhile. A loop that
    /// keeps the stream without reading it holds the command back for as long.
    public static func lines(_ tool: String, _ arguments: [String] = [], options: Options = Options()) -> AsyncThrowingStream<String, any Error> {
        let stop = CancelFlag()
        let queue = LineQueue(limit: options.maxBufferedLines, stop: stop)
        if !readsStdout(options) {
            queue.finish(ShellError.couldNotStart(tool, code: EINVAL))
        } else {
            var streaming = options
            // A stop ends the stream; it never fails it.
            streaming.returnsOutputWhenCancelled = false
            let caller = options.onLine
            streaming.onLine = { line in
                caller?(line)
                queue.push(line)
            }
            var execution = Execution(tool: tool, arguments: arguments, options: streaming, stop: stop, keepsStdout: false)
            execution.pausesStdout = { queue.isFull }
            execution.lineQueue = queue
            let final = execution
            Thread.detachNewThread {
                do {
                    let output = try final.run()
                    if output.succeeded || stop.isCancelled {
                        queue.finish()
                    } else {
                        queue.finish(ShellError.failed(output))
                    }
                } catch is CancellationError {
                    queue.finish()
                } catch {
                    queue.finish(error)
                }
            }
        }
        let owner = LineStreamOwner(queue: queue)
        return AsyncThrowingStream { try await owner.queue.next() }
    }

    /// `lines` reads stdout's pipe: a stdout sent to a file, /dev/null or `.merged` would give no line at all.
    private static func readsStdout(_ options: Options) -> Bool {
        switch options.stdout {
        case .capture: true
        case .discard, .file, .merged: false
        }
    }

    // MARK: Finding a tool

    /// The executable `tool` names: a path as it is when it's an executable file; a bare name looked up in
    /// `path` (the app's PATH by default), then in `standardFolders`. Nil when there is none.
    /// - Parameter directory: the folder a relative path (`./configure`, `bin/tool`) starts from, the
    ///   command's `options.directory`; nil: the app's current folder.
    public static func locate(_ tool: String, path: String? = nil, in directory: URL? = nil) -> URL? {
        locate(tool, path: path, in: directory, includeStandardFolders: true)
    }

    static func locate(_ tool: String, path: String?, in directory: URL?, includeStandardFolders: Bool) -> URL? {
        if tool.contains("/") {
            let expanded = (tool as NSString).expandingTildeInPath
            var url = URL(fileURLWithPath: expanded)
            if !expanded.hasPrefix("/"), let directory {
                // The folder's path with the tool's, "." left out: ./configure in /src is /src/configure.
                let parts = (directory.path + "/" + expanded).split(separator: "/").filter { $0 != "." }
                url = URL(fileURLWithPath: "/" + parts.joined(separator: "/"))
            }
            return isExecutableFile(url) ? url : nil
        }
        guard !tool.isEmpty else { return nil }
        let searchPath: String
        if includeStandardFolders {
            searchPath = path ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        } else {
            // Clean environment (`inheritsEnvironment == false`): never leak host PATH or standardFolders.
            guard let explicit = path else { return nil }
            searchPath = explicit
        }
        var folders = searchPath.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
        if includeStandardFolders {
            folders += standardFolders
        }
        return folders.lazy.map { $0.appending(path: tool) }.first(where: isExecutableFile)
    }

    static func isExecutableFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }
}
