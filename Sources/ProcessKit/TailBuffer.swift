import Foundation

/// The last `capacity` bytes appended, kept in a ring: appending writes only the new bytes, it never
/// copies what is already kept, so a program that writes for hours costs the same per read.
struct TailBuffer {
    let capacity: Int
    /// Grows up to `capacity`, then is overwritten in a circle from `head`.
    private var storage: [UInt8] = []
    /// Where the oldest byte is, once `storage` is full.
    private var head = 0

    init(capacity: Int) {
        self.capacity = max(capacity, 0)
        storage.reserveCapacity(min(self.capacity, 1 << 20))
    }

    mutating func append(_ data: Data) {
        data.withUnsafeBytes { append($0) }
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) {
        guard capacity > 0, !bytes.isEmpty, let base = bytes.baseAddress else { return }
        if bytes.count >= capacity {
            let start = bytes.count - capacity
            storage = Array(UnsafeBufferPointer(
                start: base.advanced(by: start).assumingMemoryBound(to: UInt8.self),
                count: capacity
            ))
            head = 0
            return
        }
        var offset = 0
        var remaining = bytes.count
        if storage.count < capacity {
            let room = min(capacity - storage.count, remaining)
            storage.append(contentsOf: UnsafeBufferPointer(
                start: base.assumingMemoryBound(to: UInt8.self),
                count: room
            ))
            offset += room
            remaining -= room
            if remaining == 0 { return }
        }
        // Full: the new bytes replace the oldest, wrapping at the end.
        let first = min(remaining, capacity - head)
        storage.withUnsafeMutableBytes { ring in
            ring.baseAddress!.advanced(by: head).copyMemory(from: base.advanced(by: offset), byteCount: first)
            let rest = remaining - first
            if rest > 0 {
                ring.baseAddress!.copyMemory(from: base.advanced(by: offset + first), byteCount: rest)
            }
        }
        head = (head + remaining) % capacity
    }

    /// The kept bytes, oldest first.
    var data: Data {
        guard head > 0 else { return Data(storage) }
        var result = Data(capacity: storage.count)
        result.append(contentsOf: storage[head...])
        result.append(contentsOf: storage[..<head])
        return result
    }
}
