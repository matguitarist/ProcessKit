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
        let expected = Int(proc_listallpids(nil, 0))
        guard expected > 0 else { return [] }
        // Room for those that start in between; grow and retry if the buffer fills completely.
        var capacity = expected + 64
        for attempt in 0..<4 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = Int(pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) })
            guard count > 0 else { return [] }
            if count < capacity || attempt == 3 {
                return pids.prefix(count).filter { $0 > 0 }
            }
            capacity *= 2
        }
        return []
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
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        for attempt in 0..<2 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 {
                guard let (path, arguments) = parse(buffer.prefix(size)) else { return nil }
                return RunningProcess(pid: pid, path: path, arguments: arguments)
            }
            // The process's argument buffer may have grown between the two sysctl calls.
            if errno != ENOMEM || attempt == 1 { return nil }
        }
        return nil
    }

    /// Whether a process still runs. Costs next to nothing.
    public static func isAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// KERN_PROCARGS2: the number of arguments, the program's path + NUL padded to a pointer-sized
    /// boundary (8 bytes on 64-bit macOS), then each argument with one NUL after it, so an empty
    /// argument (including an empty `argv[0]`) is a NUL alone. The environment follows and is never read.
    static func parse(_ bytes: ArraySlice<UInt8>) -> (path: String, arguments: [String])? {
        let header = MemoryLayout<Int32>.size
        guard bytes.count > header else { return nil }
        let count = Int(bytes.prefix(header).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard count >= 0 else { return nil }
        let body = bytes.dropFirst(header)
        guard let pathEnd = body.firstIndex(of: 0) else {
            return (String(decoding: body, as: UTF8.self), [])
        }
        let path = String(decoding: body[..<pathEnd], as: UTF8.self)
        let alignment = MemoryLayout<UInt>.size
        let pathWithNul = pathEnd - body.startIndex + 1
        let alignedOffset = (pathWithNul + alignment - 1) & ~(alignment - 1)
        guard alignedOffset <= body.count else { return (path, []) }
        var rest = body.dropFirst(alignedOffset)
        var arguments: [String] = []
        arguments.reserveCapacity(min(count, 64))
        while arguments.count < count, !rest.isEmpty {
            if let nul = rest.firstIndex(of: 0) {
                arguments.append(String(decoding: rest[..<nul], as: UTF8.self))
                rest = rest[rest.index(after: nul)...]
            } else {
                arguments.append(String(decoding: rest, as: UTF8.self))
                break
            }
        }
        return (path, arguments)
    }
}
