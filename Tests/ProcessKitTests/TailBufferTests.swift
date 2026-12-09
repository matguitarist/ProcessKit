import Foundation
import Testing
@testable import ProcessKit

@Suite struct TailBufferTests {
    @Test(arguments: [1, 7, 64, 1000])
    func keepsTheSameBytesAsASuffix(capacity: Int) {
        var ring = TailBuffer(capacity: capacity)
        var everything = Data()
        var generator = SystemRandomNumberGenerator()
        for round in 0..<300 {
            let count = Int.random(in: 0...(capacity * 2), using: &generator)
            let chunk = Data((0..<count).map { UInt8(truncatingIfNeeded: round &+ $0) })
            ring.append(chunk)
            everything.append(chunk)
            #expect(ring.data == everything.suffix(capacity))
        }
    }

    @Test func aSliceOfDataIsAppendedFromItsOwnStart() {
        var ring = TailBuffer(capacity: 4)
        let whole = Data("abcdefgh".utf8)
        ring.append(whole[2..<5])
        ring.append(whole[5..<8])
        #expect(ring.data == Data("efgh".utf8))
    }

    @Test func zeroKeepsNothing() {
        var ring = TailBuffer(capacity: 0)
        ring.append(Data("abc".utf8))
        #expect(ring.data.isEmpty)
    }
}
