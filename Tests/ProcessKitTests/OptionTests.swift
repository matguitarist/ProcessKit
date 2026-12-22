import Foundation
import Testing
@testable import ProcessKit

@Suite struct OptionTests {
    // MARK: Line breaks

    @Test func newlineBreaksKeepALoneCarriageReturnInTheLine() {
        var splitter = LineSplitter(breaks: .newline)
        #expect(splitter.feed(Data("pull 10%\rpull 50%\npush\r".utf8)) == ["pull 10%\rpull 50%"])
        #expect(splitter.feed(Data("\nlast\r".utf8)) == ["push"])
        #expect(splitter.finish() == "last\r")
    }

    @Test func anyBreaksStillSplitAtALoneCarriageReturn() {
        var splitter = LineSplitter()
        #expect(splitter.feed(Data("a\rb\r\nc\n".utf8)) == ["a", "b", "c"])
    }

    @Test func linesFollowTheOption() async throws {
        var lines: [String] = []
        let options = Shell.Options(lineBreaks: .newline)
        for try await line in Shell.lines("/usr/bin/printf", ["a\\rb\\r\\nc\\n"], options: options) { lines.append(line) }
        #expect(lines == ["a\rb", "c"])
        let output = try await Shell.run("/usr/bin/printf", ["a\\rb\\nc"])
        #expect(output.lines(breaks: .newline) == ["a\rb", "c"])
        #expect(output.lines == ["a", "b", "c"])
    }

    // MARK: Output of a cancelled run

    @Test func aCancelledRunCanReturnItsOutput() async throws {
        // Cancel only once the line is out, however slow the machine.
        let begun = OSAllocatedUnfairLockBox(false)
        let options = Shell.Options(onLine: { _ in begun.set(true) }, returnsOutputWhenCancelled: true)
        let task = Task { try await Shell.run("/bin/sh", ["-c", "echo begun; sleep 30"], options: options) }
        #expect(await eventually { begun.get() })
        task.cancel()
        let output = try await task.value
        #expect(output.cancelled)
        #expect(output.signal == SIGTERM)
        #expect(output.status == 128 + SIGTERM)
        #expect(output.text == "begun\n")
    }

    @Test func aCancelFlagRunSyncCanReturnItsOutput() async throws {
        let flag = Shell.CancelFlag()
        let finished = Task.detached {
            try Shell.runSync("/bin/sleep", ["30"], options: Shell.Options(cancel: flag, returnsOutputWhenCancelled: true))
        }
        try await Task.sleep(for: .milliseconds(200))
        flag.cancel()
        let output = try await finished.value
        #expect(output.cancelled)
        #expect(output.signal == SIGTERM)
    }

    @Test func withoutTheOptionCancellingStillThrows() async throws {
        let task = Task { try await Shell.run("/bin/sleep", ["30"]) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aTimeoutMarksTheOutput() async throws {
        do {
            _ = try await Shell.run("/bin/sleep", ["30"], timeout: .milliseconds(200))
            Issue.record("expected a timeout")
        } catch let ShellError.timedOut(output) {
            #expect(output.timedOut)
            #expect(!output.cancelled)
        }
    }

    // MARK: stderr read back from a file

    @Test func aStderrFileIsReadBackIntoTheOutput() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let errors = folder.appending(path: "errors.txt")
        let options = Shell.Options(stdout: .discard, stderr: .file(errors), readsBackStderr: true)
        let output = try await Shell.run("/bin/sh", ["-c", "echo 'ssh: Could not resolve hostname' >&2; exit 255"], options: options)
        #expect(output.status == 255)
        #expect(output.message == "ssh: Could not resolve hostname")
        #expect(ShellError.failed(output).localizedDescription == "ssh: Could not resolve hostname")
    }

    @Test func aBigStderrFileKeepsItsEnd() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let errors = folder.appending(path: "errors.txt")
        let options = Shell.Options(stderr: .file(errors), readsBackStderr: true)
        let output = try await Shell.run("/bin/sh", ["-c", "head -c 200000 /dev/zero | tr '\\0' x >&2; echo; echo last words >&2"], options: options)
        #expect(output.stderr.count == Execution.stderrTail)
        #expect(output.errorText.hasSuffix("last words\n"))
    }

    @Test func withoutTheOptionAStderrFileStaysOutOfTheOutput() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let errors = folder.appending(path: "errors.txt")
        let output = try await Shell.run("/bin/sh", ["-c", "echo no >&2"], options: Shell.Options(stderr: .file(errors)))
        #expect(output.stderr.isEmpty)
    }

    // MARK: Separate stderr streaming callbacks

    @Test func stderrCallbacksStreamIndependentlyFromStdout() async throws {
        let outLines = OSAllocatedUnfairLockBox<[String]>([])
        let errLines = OSAllocatedUnfairLockBox<[String]>([])
        let errChunks = OSAllocatedUnfairLockBox<Data>(Data())
        let options = Shell.Options(
            onLine: { line in outLines.update { $0.append(line) } },
            onStderrChunk: { chunk in errChunks.update { $0.append(chunk) } },
            onStderrLine: { line in errLines.update { $0.append(line) } }
        )
        let output = try await Shell.run(
            "/bin/sh",
            ["-c", "printf 'out1\\n'; printf 'err1\\nerr2\\rerr3' >&2; printf 'out2'"],
            options: options
        )
        #expect(output.succeeded)
        #expect(outLines.get() == ["out1", "out2"])
        #expect(errLines.get() == ["err1", "err2", "err3"])
        #expect(String(decoding: errChunks.get(), as: UTF8.self) == "err1\nerr2\rerr3")
        #expect(output.text == "out1\nout2")
        #expect(output.errorText == "err1\nerr2\rerr3")
    }

    @Test func stderrCallbacksAreNotCalledWhenStderrIsMerged() async throws {
        let outLines = OSAllocatedUnfairLockBox<[String]>([])
        let errLines = OSAllocatedUnfairLockBox<[String]>([])
        let options = Shell.Options(
            stderr: .merged,
            onLine: { line in outLines.update { $0.append(line) } },
            onStderrLine: { line in errLines.update { $0.append(line) } }
        )
        let output = try await Shell.run("/bin/sh", ["-c", "echo out; echo err >&2"], options: options)
        #expect(output.succeeded)
        #expect(outLines.get() == ["out", "err"])
        #expect(errLines.get().isEmpty)
    }
}
