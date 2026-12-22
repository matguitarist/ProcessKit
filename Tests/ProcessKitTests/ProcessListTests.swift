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
        // XNU pads exec_path + NUL ("/bin/x\0" = 7 bytes) to an 8-byte boundary (1 padding NUL).
        var bytes = withUnsafeBytes(of: Int32(3)) { Array($0) }
        bytes += Array("/bin/x\0\0x\0\0b\0SECRET=1\0".utf8)
        let parsed = try #require(ProcessList.parse(bytes[...]))
        #expect(parsed.path == "/bin/x" && parsed.arguments == ["x", "", "b"])
        // Cut short: what could be read, never a crash.
        #expect(ProcessList.parse(bytes.prefix(12))?.arguments == ["x"] || ProcessList.parse(bytes.prefix(12))?.arguments == [])
        #expect(ProcessList.parse(bytes.prefix(4)) == nil)
    }

    @Test func preservesEmptyArgv0WithoutPullingInEnvironment() throws {
        // "/bin/sleep\0" is 11 bytes -> 5 padding NULs to reach 16 bytes -> "\0" is empty argv[0].
        var bytes = withUnsafeBytes(of: Int32(2)) { Array($0) }
        bytes += Array("/bin/sleep\0\0\0\0\0\0\0arg1\0SECRET=1\0".utf8)
        let parsed = try #require(ProcessList.parse(bytes[...]))
        #expect(parsed.path == "/bin/sleep")
        #expect(parsed.arguments == ["", "arg1"])
    }

    @Test func liveProcessWithEmptyArgv0PreservesIt() async throws {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(""), strdup("30"), nil]
        defer { for p in argv { free(p) } }
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("SECRET=1"), nil]
        defer { for p in envp { free(p) } }
        let result = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, envp)
        try #require(result == 0)
        defer {
            kill(pid, SIGKILL)
            var st: Int32 = 0
            _ = waitpid(pid, &st, 0)
        }
        #expect(await eventually { ProcessList.process(pid)?.arguments == ["", "30"] })
        let info = try #require(ProcessList.process(pid))
        #expect(info.path == "/bin/sleep")
        #expect(info.arguments == ["", "30"])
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
