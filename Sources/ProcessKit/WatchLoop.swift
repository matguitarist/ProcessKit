import Darwin
import Foundation
import os

private typealias KEvent = Darwin.kevent

/// Thread-safe trigger for a `WatchLoop`'s `kqueue` `EVFILT_USER` event.
/// Holds the kqueue descriptor behind a lock so `signal()` never calls `kevent` on a closed or reused fd.
final class Wakeup: Sendable {
    static let ident: UInt = 1
    private let descriptor: OSAllocatedUnfairLock<Int32>

    init(kqueue fd: Int32) {
        descriptor = OSAllocatedUnfairLock(initialState: fd)
    }

    func signal() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            var event = KEvent(
                ident: Self.ident,
                filter: Int16(EVFILT_USER),
                flags: 0,
                fflags: UInt32(NOTE_TRIGGER),
                data: 0,
                udata: nil
            )
            _ = kevent(fd, &event, 1, nil, 0, nil)
        }
    }

    func close() {
        let fd = descriptor.withLock { fd -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if fd >= 0 { Darwin.close(fd) }
    }
}

extension Execution {
    /// Watches a spawned command to its end on the calling thread using `kqueue`, and closes its pipes.
    func watch(_ spawned: Spawned) -> (Shell.Output, Stop?) {
        let pid = spawned.pid, path = spawned.path
        var fds = spawned.fds
        defer { fds.closeAll() }

        let clock = ContinuousClock()
        let deadline = options.timeout.map { clock.now + $0 }
        var input = spawned.pendingInput
        var inputOffset = 0
        var closeInputWhenDrained = false
        if case .data = options.input, input.isEmpty { fds.closeInput() }

        var stdout = Data()
        var stderr = Data()
        // Bounded streams keep their end in a ring instead of copying it on every read.
        var stdoutTail = options.keepsLast.map(TailBuffer.init)
        let stderrLimit = [options.keepsLast, options.outputLimit, keepsStdout ? nil : Self.stderrTail].compactMap { $0 }.min()
        var stderrTail = stderrLimit.map(TailBuffer.init)
        var truncated = false
        var stdoutSplitter = LineSplitter(breaks: options.lineBreaks, maxLength: options.maxLineLength)
        var stderrSplitter = LineSplitter(breaks: options.lineBreaks, maxLength: options.maxLineLength)
        var status: Int32?
        /// waitpid said ECHILD: other code in the app reaped the command, so its status is lost.
        var statusUnknown = false
        var exitedAt: ContinuousClock.Instant?
        var stopReason: Stop?
        var killAt: ContinuousClock.Instant?
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        // MARK: kqueue setup

        let kq = Darwin.kqueue()
        if kq >= 0 { _ = fcntl(kq, F_SETFD, FD_CLOEXEC) }
        let wakeup = Wakeup(kqueue: kq)
        defer { wakeup.close() }

        if kq >= 0 {
            var userEvent = KEvent(
                ident: Wakeup.ident,
                filter: Int16(EVFILT_USER),
                flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: 0,
                data: 0,
                udata: nil
            )
            _ = kevent(kq, &userEvent, 1, nil, 0, nil)
        }

        let stopToken = stop.addWakeup { wakeup.signal() }
        let cancelToken = options.cancel?.addWakeup { wakeup.signal() } ?? 0
        monitor?.attachWakeup(wakeup)
        lineQueue?.setSpaceAvailableHandler { wakeup.signal() }
        defer {
            stop.removeWakeup(stopToken)
            options.cancel?.removeWakeup(cancelToken)
            monitor?.detachWakeup()
            lineQueue?.setSpaceAvailableHandler(nil)
        }

        var procWatched = false
        var procExitedNotified = false
        if kq >= 0 {
            var procEvent = KEvent(
                ident: UInt(pid),
                filter: Int16(EVFILT_PROC),
                flags: UInt16(EV_ADD | EV_ONESHOT),
                fflags: UInt32(NOTE_EXIT),
                data: 0,
                udata: nil
            )
            // ESRCH means the child already exited (zombie or reaped elsewhere); waitpid handles it at once.
            if kevent(kq, &procEvent, 1, nil, 0, nil) == 0 {
                procWatched = true
            }
        }

        var stdoutEnabled = false
        var stdinEnabled = false
        if kq >= 0 {
            var initial: [KEvent] = []
            if let fd = fds.stdout {
                initial.append(KEvent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil))
                stdoutEnabled = true
            }
            if let fd = fds.stderr {
                initial.append(KEvent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil))
            }
            if let fd = fds.input {
                let wantWrite = inputOffset < input.count
                let flags: UInt16 = wantWrite ? UInt16(EV_ADD) : UInt16(EV_ADD | EV_DISABLE)
                initial.append(KEvent(ident: UInt(fd), filter: Int16(EVFILT_WRITE), flags: flags, fflags: 0, data: 0, udata: nil))
                stdinEnabled = wantWrite
            }
            if !initial.isEmpty {
                initial.withUnsafeBufferPointer { ptr in
                    _ = kevent(kq, ptr.baseAddress, Int32(ptr.count), nil, 0, nil)
                }
            }
        }

        // MARK: Stream handlers

        func handleStdout(_ bytes: UnsafeRawBufferPointer) {
            guard !truncated else { return }
            var slice = bytes
            if keepsStdout {
                if stdoutTail != nil {
                    stdoutTail!.append(bytes)
                } else if let limit = options.outputLimit, stdout.count + bytes.count > limit {
                    let remaining = max(0, limit - stdout.count)
                    slice = UnsafeRawBufferPointer(rebasing: bytes.prefix(remaining))
                    if !slice.isEmpty { stdout.append(contentsOf: slice) }
                    truncated = true
                } else {
                    stdout.append(contentsOf: bytes)
                }
            }
            if !slice.isEmpty {
                if let onChunk = options.onChunk { onChunk(Data(slice)) }
                if let onLine = options.onLine {
                    for line in stdoutSplitter.feed(slice) { onLine(line) }
                }
            }
        }

        /// The smallest of keepsLast, outputLimit (which bounds stderr too, keeping its end where the error
        /// is, and never stops) and, for `lines`, stderrTail.
        func handleStderr(_ bytes: UnsafeRawBufferPointer) {
            if let onStderrChunk = options.onStderrChunk { onStderrChunk(Data(bytes)) }
            if let onStderrLine = options.onStderrLine {
                for line in stderrSplitter.feed(bytes) { onStderrLine(line) }
            }
            if stderrTail != nil { stderrTail!.append(bytes) } else { stderr.append(contentsOf: bytes) }
        }

        /// Reads what's there now, a few chunks at most so a fast writer can't starve other fds;
        /// true at end of file. Passes a direct slice of `buffer` to avoid a per-read `Data` copy.
        func drain(_ fd: Int32, _ handle: (UnsafeRawBufferPointer) -> Void, until stopReading: () -> Bool = { false }) -> Bool {
            for _ in 0..<16 where !stopReading() {
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.withUnsafeBytes { raw in
                        handle(UnsafeRawBufferPointer(rebasing: raw[0..<count]))
                    }
                    continue
                }
                if count == 0 { return true }
                if errno == EINTR { continue }
                return errno != EAGAIN
            }
            return false
        }

        func closeStdin() {
            fds.closeInput()
            stdinEnabled = false
            input = Data()
            inputOffset = 0
            monitor?.markInputClosed()
        }

        func beginStop(_ reason: Stop) {
            guard stopReason == nil else { return }
            stopReason = reason
            // End of file first, so ssh's remote side ends even if the signal races.
            closeStdin()
            if status == nil {
                kill(-pid, SIGTERM)
                kill(pid, SIGTERM)
                killAt = clock.now + options.gracePeriod
            }
        }

        func pollInteractiveInput() {
            guard fds.input != nil, stopReason == nil, let pending = monitor?.takePendingInput() else { return }
            if !pending.data.isEmpty { input.append(pending.data) }
            if pending.shouldClose { closeInputWhenDrained = true }
            if closeInputWhenDrained && inputOffset >= input.count {
                closeStdin()
            }
        }

        // MARK: Event loop

        var events = [KEvent](repeating: KEvent(), count: 8)
        var changes: [KEvent] = []
        changes.reserveCapacity(2)

        while true {
            // Reap without blocking.
            if status == nil {
                var raw: Int32 = 0
                let reaped = waitpid(pid, &raw, WNOHANG)
                if reaped == pid {
                    status = raw
                    exitedAt = clock.now
                    killAt = nil
                    monitor?.markExited()
                    closeStdin()
                    // Whatever a stopped command left running goes with it.
                    if stopReason != nil { kill(-pid, SIGKILL) }
                } else if reaped == -1, errno != EINTR {
                    status = 0
                    statusUnknown = true
                    exitedAt = clock.now
                    killAt = nil
                    monitor?.markExited()
                    closeStdin()
                }
            }

            pollInteractiveInput()

            // Stops.
            if stop.isCancelled || options.cancel?.isCancelled == true { beginStop(.cancelled) }
            if let deadline, status == nil, clock.now >= deadline { beginStop(.timedOut) }
            if truncated {
                beginStop(.outputLimit)
                if fds.stdout != nil {
                    fds.closeStdout()
                    stdoutEnabled = false
                }
            }
            if let killTime = killAt, status == nil, clock.now >= killTime {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
                killAt = nil
            }

            let paused = pausesStdout?() == true && fds.stdout != nil
            if status != nil, !fds.hasOutput { break }
            // The reader being behind isn't a program holding the pipe: the drain time waits for it.
            if paused, exitedAt != nil { exitedAt = clock.now }
            if let exitedAt, !paused, clock.now - exitedAt >= Self.drainTime {
                fds.closeOutputs()
                stdoutEnabled = false
                break
            }

            guard kq >= 0 else {
                // Should never happen unless the process exhausted file descriptors.
                usleep(2_000)
                continue
            }

            // Synchronize dynamic filter states (stdout pause/resume, stdin pending data).
            changes.removeAll(keepingCapacity: true)
            if let fd = fds.stdout {
                let wantStdout = !paused
                if wantStdout != stdoutEnabled {
                    changes.append(KEvent(
                        ident: UInt(fd),
                        filter: Int16(EVFILT_READ),
                        flags: UInt16(wantStdout ? EV_ENABLE : EV_DISABLE),
                        fflags: 0,
                        data: 0,
                        udata: nil
                    ))
                    stdoutEnabled = wantStdout
                }
            }
            if let fd = fds.input {
                let wantStdin = inputOffset < input.count
                if wantStdin != stdinEnabled {
                    changes.append(KEvent(
                        ident: UInt(fd),
                        filter: Int16(EVFILT_WRITE),
                        flags: UInt16(wantStdin ? EV_ENABLE : EV_DISABLE),
                        fflags: 0,
                        data: 0,
                        udata: nil
                    ))
                    stdinEnabled = wantStdin
                }
            }

            // Compute exact next timer deadline; nil means wait indefinitely (0 Hz idle wakeups).
            var nextWake: ContinuousClock.Instant?
            func consider(_ instant: ContinuousClock.Instant) {
                if let current = nextWake {
                    if instant < current { nextWake = instant }
                } else {
                    nextWake = instant
                }
            }
            if status == nil, stopReason == nil, let deadline { consider(deadline) }
            if status == nil, let killAt { consider(killAt) }
            if status != nil, !paused, fds.hasOutput, let exitedAt { consider(exitedAt + Self.drainTime) }
            if status == nil, (!procWatched || procExitedNotified) {
                consider(clock.now + .milliseconds(1))
            }

            var ts = nextWake.map { Self.makeTimespec(from: clock.now, to: $0) }
            let ready: Int32 = changes.withUnsafeBufferPointer { changesPtr in
                events.withUnsafeMutableBufferPointer { eventsPtr in
                    if ts != nil {
                        return withUnsafePointer(to: &ts!) { tsPtr in
                            kevent(kq, changesPtr.baseAddress, Int32(changesPtr.count), eventsPtr.baseAddress, Int32(eventsPtr.count), tsPtr)
                        }
                    } else {
                        return kevent(kq, changesPtr.baseAddress, Int32(changesPtr.count), eventsPtr.baseAddress, Int32(eventsPtr.count), nil)
                    }
                }
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            for index in 0..<Int(ready) {
                let event = events[index]
                if event.flags & UInt16(EV_ERROR) != 0 { continue }
                switch Int32(event.filter) {
                case EVFILT_USER:
                    break
                case EVFILT_PROC:
                    procExitedNotified = true
                case EVFILT_READ:
                    if let fd = fds.stdout, Int32(event.ident) == fd {
                        if drain(fd, handleStdout, until: { (pausesStdout?() == true) || truncated }) {
                            fds.closeStdout()
                            stdoutEnabled = false
                        }
                    } else if let fd = fds.stderr, Int32(event.ident) == fd {
                        if drain(fd, handleStderr) {
                            fds.closeStderr()
                        }
                    }
                case EVFILT_WRITE:
                    if let fd = fds.input, Int32(event.ident) == fd, inputOffset < input.count {
                        let written = input.withUnsafeBytes { bytes in
                            write(fd, bytes.baseAddress! + inputOffset, bytes.count - inputOffset)
                        }
                        if written > 0 {
                            inputOffset += written
                            if inputOffset >= input.count {
                                input = Data()
                                inputOffset = 0
                                if case .data = options.input {
                                    closeStdin()
                                } else if closeInputWhenDrained {
                                    closeStdin()
                                }
                            } else if inputOffset >= 64 * 1024, inputOffset * 2 >= input.count {
                                input = Data(input[inputOffset...])
                                inputOffset = 0
                            }
                        } else if written < 0, errno != EAGAIN, errno != EINTR {
                            // The command closed its stdin (EPIPE): the rest isn't wanted.
                            closeStdin()
                        }
                    }
                default:
                    break
                }
            }
        }

        if let onLine = options.onLine, let last = stdoutSplitter.finish() { onLine(last) }
        if let onStderrLine = options.onStderrLine, let last = stderrSplitter.finish() { onStderrLine(last) }

        if let stdoutTail { stdout = stdoutTail.data }
        if let stderrTail { stderr = stderrTail.data }

        if options.readsBackStderr, case .file(let file) = options.stderr, let handle = try? FileHandle(forReadingFrom: file) {
            // The end of the file, enough for an error message.
            if let size = try? handle.seekToEnd(), size > UInt64(Self.stderrTail) {
                try? handle.seek(toOffset: size - UInt64(Self.stderrTail))
            } else {
                try? handle.seek(toOffset: 0)
            }
            stderr = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
        }

        let raw = status ?? 0
        let signal = raw & 0x7F
        let output = Shell.Output(
            tool: path, arguments: arguments,
            status: statusUnknown ? -1 : signal == 0 ? (raw >> 8) & 0xFF : 128 + signal,
            signal: statusUnknown || signal == 0 ? nil : signal,
            stdout: stdout, stderr: stderr, truncated: truncated,
            cancelled: stopReason == .cancelled, timedOut: stopReason == .timedOut,
            statusUnknown: statusUnknown
        )
        return (output, stopReason)
    }

    private static func makeTimespec(from now: ContinuousClock.Instant, to target: ContinuousClock.Instant) -> timespec {
        if target <= now { return timespec(tv_sec: 0, tv_nsec: 0) }
        let delta = target - now
        let (seconds, attoseconds) = delta.components
        // Clamp to 24 hours per kevent call so huge timeouts never hit EINVAL.
        let clampedSeconds = min(max(seconds, 0), 86_400)
        let nanos = seconds > 86_400 ? 0 : Int(max(attoseconds, 0) / 1_000_000_000)
        return timespec(tv_sec: Int(clampedSeconds), tv_nsec: nanos)
    }
}
