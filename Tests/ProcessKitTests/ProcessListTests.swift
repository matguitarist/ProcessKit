import Foundation
import Testing
@testable import ProcessKit

struct ProcessListTests {
    @Test func listsEveryProcessNotAQuarterOfThem() async throws {
        let command = try Shell.start("/bin/sleep", ["30"])
        defer { command.stop() }
        let pids = ProcessList.pids()
        #expect(pids.contains(getpid()) && pids.contains(command.pid) && pids.contains(1))
        #expect(Set(pids).count == pids.count)
        // ps counts them its own way; processes come and go between the two.
        let ps = try await Shell.run("/bin/ps", ["-axo", "pid="]).check().lines.count
        #expect(Double(pids.count) > Double(ps) * 0.8)
    }

    @Test func readsAProgramAndItsArguments() async throws {
        // Not /bin/sh: it replaces itself with /bin/bash just after it starts, so its path changes between two reads.
        let command = try Shell.start("/bin/bash", ["-c", "sleep 30; :", "", "été", "last"])
        defer { command.stop() }
        #expect(await eventually { ProcessList.process(command.pid)?.arguments.last == "last" })
        let process = try #require(ProcessList.process(command.pid))
        #expect(process.arguments.suffix(4) == ["sleep 30; :", "", "été", "last"])
        #expect(ProcessList.path(of: command.pid)?.hasPrefix("/bin/") == true)
        #expect(await ProcessList.snapshot().contains(process))
    }

    @Test func anEmptyArgumentNeverPullsInTheEnvironment() throws {
        var bytes = withUnsafeBytes(of: Int32(3)) { Array($0) }
        bytes += Array("/bin/x\0\0\0\0x\0\0b\0SECRET=1\0".utf8)
        let parsed = try #require(ProcessList.parse(bytes[...]))
        #expect(parsed.path == "/bin/x" && parsed.arguments == ["x", "", "b"])
        // Cut short: what could be read, never a crash.
        #expect(ProcessList.parse(bytes.prefix(12))?.arguments == ["x"] || ProcessList.parse(bytes.prefix(12))?.arguments == [])
        #expect(ProcessList.parse(bytes.prefix(4)) == nil)
    }

    @Test func knowsWhenAProcessHasEnded() async throws {
        let command = try Shell.start("/bin/sleep", ["30"])
        #expect(ProcessList.isAlive(command.pid) && ProcessList.isAlive(getpid()) && ProcessList.isAlive(1))
        command.stop()
        _ = await command.wait()
        #expect(!ProcessList.isAlive(command.pid) && ProcessList.process(command.pid) == nil && ProcessList.path(of: command.pid) == nil)
        #expect(!ProcessList.isAlive(0) && !ProcessList.isAlive(-1))
    }
}
