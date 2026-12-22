import Darwin
import Foundation

/// One run of a command: posix_spawn (`Spawn.swift`), then a `kqueue` loop on the calling thread
/// (`WatchLoop.swift`) that reads stdout and stderr, writes stdin, and watches for exit, timeout and stop.
struct Execution {
    let tool: String
    let arguments: [String]
    let options: Shell.Options
    /// Set when the task is cancelled or the stream ends.
    let stop: Shell.CancelFlag
    /// False for `lines`: stdout goes to `onLine` only.
    var keepsStdout = true
    /// Set for `Shell.start`: told when the command has ended, asked for interactive stdin / close.
    var monitor: Shell.Monitor?
    /// Set for `lines`: true while the reader is behind, so stdout isn't read (its pipe fills and the
    /// command waits) while stderr, the timeout and a stop are still watched.
    var pausesStdout: (@Sendable () -> Bool)?
    /// Set for `lines`: notifies `WatchLoop` when room opens up in the line queue so stdout resumes.
    var lineQueue: LineQueue?

    /// How long the pipes may stay open once the command has ended: a program it left running in the
    /// background (ssh -f, a daemon) can hold them open forever.
    static let drainTime: Duration = .milliseconds(500)
    /// The most stderr kept when stdout isn't (`lines`), enough for an error message.
    static let stderrTail = 64 * 1024

    enum Stop { case cancelled, timedOut, outputLimit }

    /// A started command: its id and the parent's ends of its pipes.
    struct Spawned {
        let pid: pid_t
        let path: String
        let fds: Descriptors
        let pendingInput: Data
    }

    /// Starts the command and waits for it: the output, or `CancellationError` (unless
    /// `returnsOutputWhenCancelled`) or `ShellError.timedOut`.
    func run() throws -> Shell.Output {
        let (output, stopReason) = watch(try spawn())
        switch stopReason {
        case .cancelled where !options.returnsOutputWhenCancelled: throw CancellationError()
        case .timedOut: throw ShellError.timedOut(output)
        case .cancelled, .outputLimit, nil: return output
        }
    }

    /// posix_spawn with the pipes and attributes the options ask for. Throws before anything runs.
    func spawn() throws -> Spawned {
        guard options.stdout != .merged else {
            throw ShellError.couldNotStart(tool, code: EINVAL)
        }
        let environment = makeEnvironment()
        guard let url = Shell.locate(
            tool,
            path: environment["PATH"],
            in: options.directory,
            includeStandardFolders: options.inheritsEnvironment
        ) else {
            throw ShellError.notFound(tool)
        }
        let path = url.path
        if stop.isCancelled || options.cancel?.isCancelled == true { throw CancellationError() }

        // MARK: Pipes and file actions

        var fds = Descriptors()
        var started = false
        defer { if !started { fds.closeAll() } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        // Register chdir before opening any .file destinations so a missing directory fails
        // posix_spawn before creating or truncating stdout/stderr files.
        if let directory = options.directory {
            posix_spawn_file_actions_addchdir_np(&actions, directory.path)
        }

        var pendingInput = Data()
        switch options.input {
        case .none:
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        case .file(let file):
            posix_spawn_file_actions_addopen(&actions, 0, file.path, O_RDONLY, 0)
        case .data(let data):
            let pipe = try fds.pipe(tool: path)
            fds.input = pipe.write
            fds.childEnds.append(pipe.read)
            posix_spawn_file_actions_adddup2(&actions, pipe.read, 0)
            pendingInput = data
        case .open:
            let pipe = try fds.pipe(tool: path)
            fds.input = pipe.write
            fds.childEnds.append(pipe.read)
            posix_spawn_file_actions_adddup2(&actions, pipe.read, 0)
        }

        switch options.stdout {
        case .capture:
            let pipe = try fds.pipe(tool: path)
            fds.stdout = pipe.read
            fds.childEnds.append(pipe.write)
            posix_spawn_file_actions_adddup2(&actions, pipe.write, 1)
        case .discard:
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        case .file(let file):
            posix_spawn_file_actions_addopen(&actions, 1, file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        case .merged:
            // Rejected above before setting up any file actions.
            throw ShellError.couldNotStart(path, code: EINVAL)
        }

        switch options.stderr {
        case .capture:
            let pipe = try fds.pipe(tool: path)
            fds.stderr = pipe.read
            fds.childEnds.append(pipe.write)
            posix_spawn_file_actions_adddup2(&actions, pipe.write, 2)
        case .merged:
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
        case .discard:
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        case .file(let file):
            if case .file(let out) = options.stdout, Self.sameFile(out, file) {
                // Opened twice, each would empty the file and write from its own offset over the other.
                posix_spawn_file_actions_adddup2(&actions, 1, 2)
            } else {
                posix_spawn_file_actions_addopen(&actions, 2, file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            }
        }

        // MARK: Attributes

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Only the descriptors set up above reach the child; it leads a process group of its own, so a stop
        // reaches what it started too; signals the app ignores or blocks (SIGPIPE) are back to normal.
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults: sigset_t = 0
        for signal in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD, SIGALRM, SIGUSR1, SIGUSR2, SIGTTIN, SIGTTOU] {
            defaults |= 1 << sigset_t(signal - 1)
        }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask: sigset_t = 0
        posix_spawnattr_setsigmask(&attributes, &mask)
        if options.disclaimsResponsibility { _ = Responsibility.disclaim?(&attributes, 1) }

        // MARK: Spawn

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in envp { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        // The child has its own copies; ours must close, or reads never see end of file.
        fds.closeChildEnds()
        guard result == 0 else { throw ShellError.couldNotStart(path, code: result) }
        started = true
        return Spawned(pid: pid, path: path, fds: fds, pendingInput: pendingInput)
    }

    /// Whether two file URLs name the same file, through `.`, `..`, symbolic links, hard links,
    /// and case differences on case-insensitive volumes (such as default APFS).
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let aStd = URL(fileURLWithPath: a.standardizedFileURL.path)
        let bStd = URL(fileURLWithPath: b.standardizedFileURL.path)

        let idA = try? aStd.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let idB = try? bStd.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let idA, let idB {
            return idA.isEqual(idB)
        }
        // If one file exists and the other doesn't, they cannot be the same file.
        if (idA == nil) != (idB == nil) {
            return false
        }

        // Neither file exists yet: compare parent directories and filenames using the volume's case rules.
        let aParent = URL(fileURLWithPath: aStd.deletingLastPathComponent().resolvingSymlinksInPath().path)
        let bParent = URL(fileURLWithPath: bStd.deletingLastPathComponent().resolvingSymlinksInPath().path)
        let aName = aStd.lastPathComponent
        let bName = bStd.lastPathComponent

        let parentIdA = try? aParent.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let parentIdB = try? bParent.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let parentIdA, let parentIdB {
            guard parentIdA.isEqual(parentIdB) else { return false }
            let caseSensitive = volumeIsCaseSensitive(at: aParent)
            return caseSensitive
                ? aName == bName
                : aName.caseInsensitiveCompare(bName) == .orderedSame
        }

        let pathA = aStd.resolvingSymlinksInPath().path
        let pathB = bStd.resolvingSymlinksInPath().path
        let caseSensitive = volumeIsCaseSensitive(at: aParent)
        return caseSensitive
            ? pathA == pathB
            : pathA.caseInsensitiveCompare(pathB) == .orderedSame
    }

    private static func volumeIsCaseSensitive(at url: URL) -> Bool {
        var current = url
        while true {
            if let value = try? current.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames {
                return value
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return true }
            current = parent
        }
    }

    // MARK: Environment

    private func makeEnvironment() -> [String: String] {
        var environment = options.inheritsEnvironment ? ProcessInfo.processInfo.environment : [:]
        environment.merge(options.environment) { _, new in new }
        return environment
    }
}

/// The parent's ends of the pipes, closed once each.
struct Descriptors {
    var input: Int32?
    var stdout: Int32?
    var stderr: Int32?
    var childEnds: [Int32] = []

    var hasOutput: Bool { stdout != nil || stderr != nil }

    /// A pipe whose ends don't leak into other programs the app starts, with the parent's end
    /// non-blocking, and no SIGPIPE when writing to a command that closed its stdin.
    ///
    /// macOS has no pipe2(O_CLOEXEC), so between pipe() and fcntl() the ends are inheritable for a moment.
    /// That window is closed for every spawn that matters here: ProcessKit's own use POSIX_SPAWN_CLOEXEC_DEFAULT,
    /// and Foundation's `Process` passes a child only its three standard descriptors (checked on macOS 27:
    /// a pipe without FD_CLOEXEC doesn't reach its child). Only code in the app that forks and execs by
    /// itself (popen, a C library) could catch an end then; a lock can't cover spawns ProcessKit doesn't
    /// make, so none is taken. A leaked end at worst delays end of file: `drainTime` bounds that for stdout
    /// and stderr, and a leaked stdin write end keeps the command's stdin open until that other child ends.
    mutating func pipe(tool: String) throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [0, 0]
        guard Darwin.pipe(&ends) == 0 else { throw ShellError.couldNotStart(tool, code: errno) }
        for fd in ends {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
        return (ends[0], ends[1])
    }

    /// Makes the parent's ends non-blocking, once the child has its own.
    mutating func closeChildEnds() {
        for fd in childEnds { close(fd) }
        childEnds = []
        for fd in [input, stdout, stderr].compactMap({ $0 }) {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
    }

    mutating func closeInput() { if let fd = input { close(fd); input = nil } }
    mutating func closeStdout() { if let fd = stdout { close(fd); stdout = nil } }
    mutating func closeStderr() { if let fd = stderr { close(fd); stderr = nil } }
    mutating func closeOutputs() { closeStdout(); closeStderr() }

    mutating func closeAll() {
        closeInput()
        closeOutputs()
        for fd in childEnds { close(fd) }
        childEnds = []
    }
}

/// responsibility_spawnattrs_setdisclaim, a private call Terminal uses; nil if macOS ever drops it.
private enum Responsibility {
    typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    static let disclaim: Disclaim? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(symbol, to: Disclaim.self)
    }()
}
