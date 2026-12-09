import Foundation
import Testing
import ProcessKit

@Suite struct KeepsLastTests {
    @Test func aLongRunningCommandKeepsOnlyTheEndOfItsOutputAndIsNotStopped() async throws {
        let lines = OSAllocatedUnfairLockBox(0)
        var options = Shell.Options(keepsLast: 1000, onLine: { _ in lines.update { $0 += 1 } })
        options.stderr = .capture
        // About 2 MB on stdout and 200 KB on stderr, then a last line.
        let output = try await Shell.run("/bin/sh", ["-c", "i=0; while [ $i -lt 20000 ]; do echo \"line $i of some length to fill up the output\"; i=$((i+1)); done; yes err | head -c 200000 >&2; echo last"], options: options)
        #expect(output.succeeded)
        #expect(!output.truncated)
        #expect(output.stdout.count <= 1000 && output.stderr.count <= 1000)
        #expect(output.text.hasSuffix("last\n"))
        #expect(lines.get() == 20001)
    }

    @Test func keepsExactlyTheLastBytesOfBothStreams() async throws {
        for keep in [1, 10, 65_536, 100_000] {
            let output = try await Shell.run("/bin/sh", ["-c", "seq 1 100000; seq 1 100000 >&2"], options: Shell.Options(keepsLast: keep))
            let full = Data((1...100_000).map { "\($0)\n" }.joined().utf8)
            #expect(output.stdout == full.suffix(keep), "keep \(keep)")
            #expect(output.stderr == full.suffix(keep), "keep \(keep)")
        }
    }

    @Test func aShortOutputIsKeptWhole() async throws {
        let output = try await Shell.run("/bin/sh", ["-c", "echo out; echo err >&2"], options: Shell.Options(keepsLast: 1000))
        #expect(output.text == "out\n" && output.errorText == "err\n")
    }

    @Test func aFailedStreamCarriesTheEndOfALongStderr() async throws {
        do {
            for try await _ in Shell.lines("/bin/sh", ["-c", "seq 1 100000 >&2; echo 'last words' >&2; exit 1"]) {}
            Issue.record("expected a failure")
        } catch let ShellError.failed(output) {
            #expect(output.stderr.count == 64 * 1024)
            #expect(output.message.hasSuffix("last words"))
        }
    }
}
