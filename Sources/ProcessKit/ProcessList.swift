import Darwin
import Foundation

/// A process on this Mac, whoever started it: its program and arguments.
public struct RunningProcess: Sendable, Equatable, Identifiable {
    public var pid: pid_t
    /// The program's path as it was started: usually absolute, but a command started by a relative path keeps it.
    public var path: String
    /// Its arguments, the program's own name first.
    public var arguments: [String]

    public var id: pid_t { pid }

    public init(pid: pid_t, path: String, arguments: [String]) {
        self.pid = pid
        self.path = path
        self.arguments = arguments
    }
}

/// The processes running on this Mac.
public enum ProcessList {
    /// Every process id, other people's and the system's too.
    public static func pids() -> [pid_t] {
        // proc_listallpids takes a size in bytes and answers with a number of processes.
        let expected = proc_listallpids(nil, 0)
        guard expected > 0 else { return [] }
        // Room for those that start in between.
        var pids = [pid_t](repeating: 0, count: Int(expected) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return pids.prefix(max(Int(count), 0)).filter { $0 > 0 }
    }

    /// The full path of a process's program; nil once it has ended.
    public static func path(of pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE, which Swift doesn't import.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    /// The processes whose arguments macOS lets this app read: this person's. About 15 ms of work for 900 processes,
    /// off the caller's thread; to follow one process, ask `isAlive` instead.
    public static func snapshot() async -> [RunningProcess] {
        await Task.detached { pids().compactMap(process) }.value
    }

    /// One process with its arguments; nil once it has ended, or when it's someone else's.
    public static func process(_ pid: pid_t) -> RunningProcess? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        guard let (path, arguments) = parse(buffer.prefix(size)) else { return nil }
        return RunningProcess(pid: pid, path: path, arguments: arguments)
    }

    /// Whether a process still runs. Costs next to nothing.
    public static func isAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// KERN_PROCARGS2: the number of arguments, the program's path, zeros up to the arguments, then each argument
    /// with one zero after it, so an empty argument is a zero alone. The environment follows, and is never read.
    static func parse(_ bytes: ArraySlice<UInt8>) -> (path: String, arguments: [String])? {
        let header = MemoryLayout<Int32>.size
        guard bytes.count > header else { return nil }
        let count = bytes.prefix(header).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var rest = bytes.dropFirst(header)
        func next() -> String {
            let text = rest.prefix { $0 != 0 }
            rest = rest.dropFirst(text.count + 1)
            return String(decoding: text, as: UTF8.self)
        }
        let path = next()
        rest = rest.drop { $0 == 0 }
        var arguments: [String] = []
        while arguments.count < Int(count), !rest.isEmpty { arguments.append(next()) }
        return (path, arguments)
    }
}
