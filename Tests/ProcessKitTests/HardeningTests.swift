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
