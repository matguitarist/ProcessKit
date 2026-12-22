import Foundation
import os

/// The lines `Shell.lines` has read and its loop hasn't taken yet, at most `limit` before the command's
/// stdout stops being read. The command's thread pushes; the loop's task takes, waiting when it's empty.
final class LineQueue: Sendable {
    private struct State {
        var lines: [String] = []
        var first = 0
        var end: (any Error)??
        var waiter: CheckedContinuation<String?, any Error>?
        var onSpaceAvailable: (@Sendable () -> Void)?
    }
    let limit: Int
    let stop: Shell.CancelFlag
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(limit: Int, stop: Shell.CancelFlag) {
        self.limit = max(limit, 1)
        self.stop = stop
    }

    /// True while `limit` lines wait, unless the command is being stopped (its rest is dropped then).
    var isFull: Bool {
        !stop.isCancelled && state.withLock { $0.lines.count - $0.first >= limit }
    }

    /// Registers a callback invoked when the queue transitions from full to having room again.
    func setSpaceAvailableHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onSpaceAvailable = handler }
    }

    /// Exposed for unit tests to verify consumed slots do not retain large line strings.
    var debugSlots: [String] {
        state.withLock { $0.lines }
    }

    func push(_ line: String) {
        if stop.isCancelled { return }
        let waiter: CheckedContinuation<String?, any Error>? = state.withLock { state in
            if stop.isCancelled { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.lines.append(line)
            return nil
        }
        waiter?.resume(returning: line)
    }

    /// Stops yielding immediately, discards any buffered lines, and wakes a waiting consumer with nil.
    func cancel() {
        stop.cancel()
        let waiter: CheckedContinuation<String?, any Error>? = state.withLock { state in
            state.lines.removeAll()
            state.first = 0
            if state.end == nil { state.end = .some(nil) }
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }

    /// No more lines: the stream ends after those waiting, with `error` if there is one.
    func finish(_ error: (any Error)? = nil) {
        let waiter: CheckedContinuation<String?, any Error>? = state.withLock { state in
            guard state.end == nil else { return nil }
            state.end = .some(error)
            defer { state.waiter = nil }
            return state.waiter
        }
        if let waiter {
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
    }

    /// The next line, nil at the end. Cancelling the task stops the command and terminates immediately
    /// without draining buffered lines.
    func next() async throws -> String? {
        if Task.isCancelled || stop.isCancelled {
            cancel()
            return nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Now { case line(String?), error(any Error), wait }
                let (now, wake): (Now, (@Sendable () -> Void)?) = state.withLock { state in
                    if stop.isCancelled {
                        state.lines.removeAll()
                        state.first = 0
                        if state.end == nil { state.end = .some(nil) }
                        return (.line(nil), nil)
                    }
                    if state.first < state.lines.count {
                        let wasFull = state.lines.count - state.first >= limit
                        let line = state.lines[state.first]
                        // Release the consumed string immediately instead of holding it until compaction.
                        state.lines[state.first] = ""
                        state.first += 1
                        // Drop what's taken once it's most of the array, so it stays small.
                        if state.first >= 1024, state.first * 2 >= state.lines.count {
                            state.lines.removeFirst(state.first)
                            state.first = 0
                        }
                        let isFullNow = state.lines.count - state.first >= limit
                        let wake = (wasFull && !isFullNow) ? state.onSpaceAvailable : nil
                        return (.line(line), wake)
                    }
                    if let end = state.end {
                        if let error = end { return (.error(error), nil) }
                        return (.line(nil), nil)
                    }
                    state.waiter = continuation
                    return (.wait, nil)
                }
                wake?()
                switch now {
                case .line(let line): continuation.resume(returning: line)
                case .error(let error): continuation.resume(throwing: error)
                case .wait: break
                }
            }
        } onCancel: {
            cancel()
        }
    }
}

/// Lives as long as the stream and its iterator: when the loop is left early, it stops the command.
final class LineStreamOwner: Sendable {
    let queue: LineQueue
    init(queue: LineQueue) { self.queue = queue }
    deinit { queue.cancel() }
}
