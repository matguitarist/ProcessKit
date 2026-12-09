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
