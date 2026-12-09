import Foundation
import Testing
@testable import ProcessKit

@Suite struct RelativeToolTests {
    @Test func aRelativeToolIsFoundInTheCommandsFolder() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appending(path: "configure")
        try "#!/bin/sh\necho configured\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let output = try await Shell.run("./configure", in: folder)
        #expect(output.text == "configured\n")
        #expect(output.tool == script.path)
        #expect(Shell.locate("./configure", in: folder)?.path == script.path)
        #expect(Shell.locate("./configure", in: folder.appending(path: "elsewhere")) == nil)
    }
}

@Suite struct ReapedElsewhereTests {
    @Test func aCommandReapedByOtherCodeIsNotASuccess() throws {
        let execution = Execution(tool: "/bin/sh", arguments: ["-c", "exit 3"], options: Shell.Options(), stop: Shell.CancelFlag())
        let spawned = try execution.spawn()
        // Other code in the app (its own waitpid, SIGCHLD ignored) takes the exit status first.
        var raw: Int32 = 0
        #expect(waitpid(spawned.pid, &raw, 0) == spawned.pid)
        let (output, _) = execution.watch(spawned)
        #expect(!output.succeeded)
        #expect(output.statusUnknown)
        #expect(ShellError.failed(output).localizedDescription == "sh ended, but its exit status was taken by other code in the app.")
    }
}

@Suite struct OutputLimitStderrTests {
    @Test func outputLimitBoundsStderrTooKeepingItsEnd() async throws {
        let options = Shell.Options(outputLimit: 1000)
        let output = try await Shell.run("/bin/sh", ["-c", "yes err | head -c 200000 >&2; echo 'the real error' >&2; echo done"], options: options)
        #expect(output.succeeded)
        #expect(!output.truncated)
        #expect(output.text == "done\n")
        #expect(output.stderr.count <= 1000)
        #expect(output.message.hasSuffix("the real error"))
    }
}

@Suite struct SameFileTests {
    @Test func stdoutAndStderrToTheSameFileKeepBoth() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "log.txt")
        // The same file named two ways.
        let other = URL(fileURLWithPath: folder.path + "/./log.txt")
        let options = Shell.Options(stdout: .file(log), stderr: .file(other))
        try await Shell.run("/bin/sh", ["-c", "echo out one; echo err >&2; echo out two"], options: options).check()
        #expect(try String(contentsOf: log, encoding: .utf8) == "out one\nerr\nout two\n")
    }
}

@Suite struct LinesDestinationTests {
    @Test func linesRefusesAStdoutItCannotRead() async throws {
        for destination in [Shell.Destination.discard, .file(FileManager.default.temporaryDirectory.appending(path: "never-\(UUID().uuidString)"))] {
            var count = 0
            await #expect(throws: ShellError.couldNotStart("/bin/echo", code: EINVAL)) {
                for try await _ in Shell.lines("/bin/echo", ["hi"], options: Shell.Options(stdout: destination)) { count += 1 }
            }
            #expect(count == 0)
        }
    }
}

@Suite struct LinesBackpressureTests {
    @Test func aSlowLoopHoldsTheCommandBackInsteadOfFillingMemory() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "done")
        var received: [String] = []
        for try await line in Shell.lines("/bin/sh", ["-c", "seq 1 200000; touch '\(marker.path)'"]) {
            if received.isEmpty {
                // A slow consumer: the command must wait for it, not run ahead into memory.
                try await Task.sleep(for: .milliseconds(700))
                #expect(!FileManager.default.fileExists(atPath: marker.path))
            }
            received.append(line)
        }
        #expect(received.count == 200_000)
        #expect(received.first == "1" && received.last == "200000")
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func theTimeoutStillCountsWhileTheLoopIsBehind() async throws {
        var count = 0
        let start = ContinuousClock.now
        do {
            for try await _ in Shell.lines("/usr/bin/yes", options: Shell.Options(timeout: .milliseconds(300), maxBufferedLines: 10)) {
                count += 1
                if count == 1 { try await Task.sleep(for: .seconds(1)) }
            }
            Issue.record("expected a timeout")
        } catch ShellError.timedOut {
            #expect(count >= 10)
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }
}
