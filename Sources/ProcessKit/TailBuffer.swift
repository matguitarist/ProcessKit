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
        guard capacity > 0, !data.isEmpty else { return }
        if data.count >= capacity {
            storage = Array(data.suffix(capacity))
            head = 0
            return
        }
        var bytes = data[...]
        if storage.count < capacity {
            let room = capacity - storage.count
            storage.append(contentsOf: bytes.prefix(room))
            bytes = bytes.dropFirst(room)
            if bytes.isEmpty { return }
        }
        // Full: the new bytes replace the oldest, wrapping at the end.
        let first = min(bytes.count, capacity - head)
        storage.withUnsafeMutableBytes { ring in
            bytes.prefix(first).withUnsafeBytes { ring.baseAddress!.advanced(by: head).copyMemory(from: $0.baseAddress!, byteCount: first) }
            let rest = bytes.count - first
            if rest > 0 {
                bytes.suffix(rest).withUnsafeBytes { ring.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: rest) }
            }
        }
        head = (head + bytes.count) % capacity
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
