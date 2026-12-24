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
            // `yes` never ends by itself, so the bound only has to be finite: GitHub's runners can be slow.
            #expect(ContinuousClock.now - start < .seconds(30))
        }
    }
}

@Suite struct CleanEnvironmentPathTests {
    @Test func inheritsEnvironmentFalseDoesNotLeakHostPATH() async throws {
        // Without PATH in options.environment, a bare tool name must not fall back to host PATH.
        await #expect(throws: ShellError.notFound("sh")) {
            try await Shell.run("sh", ["-c", "echo leaked"], options: Shell.Options(environment: ["ONLY": "1"], inheritsEnvironment: false))
        }
        // With an explicit PATH that lacks the tool, must not fall back to host PATH or standardFolders.
        await #expect(throws: ShellError.notFound("sh")) {
            try await Shell.run("sh", ["-c", "echo leaked"], options: Shell.Options(environment: ["PATH": "/nonexistent-processkit"], inheritsEnvironment: false))
        }
        // With an explicit PATH that contains the tool, lookup succeeds.
        let output = try await Shell.run("sh", ["-c", "echo ok"], options: Shell.Options(environment: ["PATH": "/bin"], inheritsEnvironment: false))
        #expect(output.succeeded && output.text == "ok\n")
    }
}

@Suite struct SpawnFileSafetyTests {
    @Test func missingDirectoryDoesNotTruncateExistingOutputFiles() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appending(path: "out.log")
        let err = folder.appending(path: "err.log")
        try "keep stdout\n".write(to: out, atomically: true, encoding: .utf8)
        try "keep stderr\n".write(to: err, atomically: true, encoding: .utf8)

        let missing = folder.appending(path: "does-not-exist", directoryHint: .isDirectory)
        await #expect(throws: ShellError.couldNotStart("/bin/echo", code: ENOENT)) {
            try await Shell.run("/bin/echo", ["hi"], options: Shell.Options(directory: missing, stdout: .file(out), stderr: .file(err)))
        }
        #expect(try String(contentsOf: out, encoding: .utf8) == "keep stdout\n")
        #expect(try String(contentsOf: err, encoding: .utf8) == "keep stderr\n")
    }

    @Test func missingDirectoryDoesNotCreateNewOutputFile() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let out = folder.appending(path: "never-created.log")
        let missing = folder.appending(path: "does-not-exist", directoryHint: .isDirectory)
        await #expect(throws: ShellError.couldNotStart("/bin/echo", code: ENOENT)) {
            try await Shell.run("/bin/echo", ["hi"], options: Shell.Options(directory: missing, stdout: .file(out)))
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test func stdoutMergedIsRejected() async throws {
        await #expect(throws: ShellError.couldNotStart("/bin/echo", code: EINVAL)) {
            try await Shell.run("/bin/echo", ["hi"], options: Shell.Options(stdout: .merged))
        }
        #expect(throws: ShellError.couldNotStart("/bin/echo", code: EINVAL)) {
            _ = try Shell.start("/bin/echo", ["hi"], options: Shell.Options(stdout: .merged))
        }
        await #expect(throws: ShellError.couldNotStart("/bin/echo", code: EINVAL)) {
            for try await _ in Shell.lines("/bin/echo", ["hi"], options: Shell.Options(stdout: .merged)) {}
        }
    }
}

@Suite struct SameFileHardeningTests {
    @Test func hardLinksRecognizedAsSameFile() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appending(path: "a.log")
        let b = folder.appending(path: "b.log")
        try Data().write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        #expect(Execution.sameFile(a, b))
        let options = Shell.Options(stdout: .file(a), stderr: .file(b))
        try await Shell.run("/bin/sh", ["-c", "echo one; echo two >&2; echo three"], options: options).check()
        #expect(try String(contentsOf: a, encoding: .utf8) == "one\ntwo\nthree\n")
    }

    @Test func caseDifferentNamesRecognizedOnCaseInsensitiveVolume() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let caseSensitive = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
        let upper = folder.appending(path: "Out.log")
        let lower = folder.appending(path: "out.log")
        // Before either file exists:
        #expect(Execution.sameFile(upper, lower) == !caseSensitive)
        if !caseSensitive {
            let options = Shell.Options(stdout: .file(upper), stderr: .file(lower))
            try await Shell.run("/bin/sh", ["-c", "echo one; echo two >&2; echo three"], options: options).check()
            #expect(try String(contentsOf: upper, encoding: .utf8) == "one\ntwo\nthree\n")
        }
    }

    @Test func distinctFilesAreNotSameFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appending(path: "existing.log")
        let missing = folder.appending(path: "missing.log")
        try Data().write(to: existing)
        #expect(!Execution.sameFile(existing, missing))
        #expect(!Execution.sameFile(folder.appending(path: "a.log"), folder.appending(path: "b.log")))
    }
}

@Suite struct OutputLimitStopTests {
    @Test func outputLimitStopsCallbacksImmediatelyWithoutExtraChunks() async throws {
        let chunkBytes = OSAllocatedUnfairLockBox(0)
        let lineBytes = OSAllocatedUnfairLockBox(0)
        let limit = 500
        let options = Shell.Options(
            outputLimit: limit,
            onChunk: { chunk in chunkBytes.update { $0 += chunk.count } },
            onLine: { line in lineBytes.update { $0 += line.utf8.count } }
        )
        let output = try await Shell.run("/usr/bin/yes", options: options)
        #expect(output.truncated)
        #expect(output.stdout.count == limit)
        #expect(chunkBytes.get() <= limit)
        #expect(lineBytes.get() <= limit)
    }

    @Test func outputLimitZeroDeliversNoBytes() async throws {
        let chunkCount = OSAllocatedUnfairLockBox(0)
        let options = Shell.Options(
            outputLimit: 0,
            onChunk: { _ in chunkCount.update { $0 += 1 } }
        )
        let output = try await Shell.run("/usr/bin/yes", options: options)
        #expect(output.truncated)
        #expect(output.stdout.isEmpty)
        #expect(chunkCount.get() == 0)
    }
}

@Suite struct KqueueEdgeCaseTests {
    @Test func alreadyExitedZombieChildIsReapedCleanly() async throws {
        let execution = Execution(tool: "/bin/sh", arguments: ["-c", "echo fast; exit 7"], options: Shell.Options(), stop: Shell.CancelFlag())
        let spawned = try execution.spawn()
        // Wait until the child finishes and becomes a zombie before watch() registers EVFILT_PROC.
        try await Task.sleep(for: .milliseconds(100))
        let (output, stopReason) = execution.watch(spawned)
        #expect(stopReason == nil)
        #expect(output.status == 7)
        #expect(!output.statusUnknown)
        #expect(output.text == "fast\n")
    }

    @Test func discardOutputsStillWakesImmediatelyOnExit() async throws {
        let start = ContinuousClock.now
        let output = try await Shell.run("/usr/bin/true", options: Shell.Options(stdout: .discard, stderr: .discard))
        #expect(output.succeeded)
        #expect(ContinuousClock.now - start < .seconds(2))
    }
}
