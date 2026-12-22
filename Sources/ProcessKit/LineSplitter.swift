import Foundation

/// Splits bytes into lines as they arrive. A line ends at \n, \r\n or a lone \r (the progress
/// lines of curl and FFmpeg), and a \r\n split across two reads still counts once. With
/// `.newline`, a lone \r stays in the line.
///
/// Each byte is looked at once, however many reads a long line takes. With `maxLength`, a line
/// longer than that is given in pieces of at most that many bytes (cut between characters), so a
/// program that never writes a line break can't make the pending line grow without end.
struct LineSplitter {
    private var buffer: [UInt8] = []
    /// Where the pending line starts in `buffer`.
    private var start = 0
    /// Where the next read is looked at from: the bytes before it hold no line ending.
    private var scanned = 0
    private let splitsAtCarriageReturn: Bool
    private let maxLength: Int?
    /// How many bytes `feed` has looked at, for the tests.
    private(set) var bytesExamined = 0

    init(breaks: Shell.LineBreaks = .any, maxLength: Int? = nil) {
        splitsAtCarriageReturn = breaks == .any
        self.maxLength = maxLength.map { max($0, 4) }
    }

    mutating func feed(_ data: Data) -> [String] {
        data.withUnsafeBytes { feed($0) }
    }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) -> [String] {
        if !bytes.isEmpty {
            buffer.append(contentsOf: bytes)
        }
        var lines: [String] = []
        var index = scanned
        while index < buffer.count {
            let byte = buffer[index]
            bytesExamined += 1
            if byte == 0x0A {
                lines.append(text(start..<index))
                start = index + 1
                index = start
                continue
            }
            if byte == 0x0D {
                let next = index + 1
                // A \r at the very end may be the first half of \r\n: wait for the next read.
                if next == buffer.count { break }
                if buffer[next] == 0x0A || splitsAtCarriageReturn {
                    lines.append(text(start..<index))
                    start = buffer[next] == 0x0A ? next + 1 : next
                    index = start
                    continue
                }
            }
            index += 1
            // Past the most, once the byte after the cut is known (it may continue a character).
            if let maxLength, index - start > maxLength {
                let cut = boundary(before: start + maxLength)
                lines.append(text(start..<cut))
                start = cut
            }
        }
        scanned = index
        compact()
        return lines
    }

    /// What's left after the last line ending, when the output ends without one.
    mutating func finish() -> String? {
        var rest = Array(buffer[start...])
        buffer = []
        start = 0
        scanned = 0
        if splitsAtCarriageReturn, rest.last == 0x0D { rest.removeLast() }
        return rest.isEmpty ? nil : String(decoding: rest, as: UTF8.self)
    }

    private func text(_ range: Range<Int>) -> String {
        String(decoding: buffer[range], as: UTF8.self)
    }

    /// `end`, moved back to the start of the UTF-8 character it falls inside (3 bytes at most).
    private func boundary(before end: Int) -> Int {
        var cut = end
        while cut > start, end - cut < 3, buffer[cut] & 0xC0 == 0x80 { cut -= 1 }
        return cut > start ? cut : end
    }

    /// Drops the lines already given once they are most of the buffer, so each byte moves O(1) times.
    private mutating func compact() {
        guard start > 0, start >= buffer.count / 2 else { return }
        buffer.removeFirst(start)
        scanned -= start
        start = 0
    }
}
