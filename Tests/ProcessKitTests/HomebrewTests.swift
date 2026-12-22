import Foundation
import Testing
@testable import ProcessKit

@Suite struct HomebrewTests {
    private func makeExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test func brewExecutableChecksPrefixesInOrder() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let arm = root.appending(path: "opt-homebrew", directoryHint: .isDirectory)
        let intel = root.appending(path: "usr-local", directoryHint: .isDirectory)

        #expect(Shell.brewExecutable(in: [arm, intel]) == nil)

        // Falls back to Intel prefix when Apple silicon lacks brew.
        let intelBrew = intel.appending(path: "bin/brew")
        try makeExecutable(at: intelBrew)
        #expect(Shell.brewExecutable(in: [arm, intel])?.path == intelBrew.path)

        // Prefers Apple silicon prefix when both exist.
        let armBrew = arm.appending(path: "bin/brew")
        try makeExecutable(at: armBrew)
        #expect(Shell.brewExecutable(in: [arm, intel])?.path == armBrew.path)
    }

    @Test func locateInHomebrewSupportsFormulasAndFallbackOrder() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let arm = root.appending(path: "opt-homebrew", directoryHint: .isDirectory)
        let intel = root.appending(path: "usr-local", directoryHint: .isDirectory)
        let prefixes = [arm, intel]

        // Reject empty or slash-containing tool names.
        #expect(Shell.locateInHomebrew("", in: prefixes) == nil)
        #expect(Shell.locateInHomebrew("bin/tool", in: prefixes) == nil)

        // Finds sbin tool when not in bin.
        let intelSbin = intel.appending(path: "sbin/mytool")
        try makeExecutable(at: intelSbin)
        #expect(Shell.locateInHomebrew("mytool", in: prefixes)?.path == intelSbin.path)

        // Prefers arm bin over intel sbin.
        let armBin = arm.appending(path: "bin/mytool")
        try makeExecutable(at: armBin)
        #expect(Shell.locateInHomebrew("mytool", in: prefixes)?.path == armBin.path)

        // Prefers keg-only formula opt/<formula>/bin over generic bin when formula is given.
        let kegBin = arm.appending(path: "opt/myformula@2/bin/mytool")
        try makeExecutable(at: kegBin)
        #expect(Shell.locateInHomebrew("mytool", formula: "myformula@2", in: prefixes)?.path == kegBin.path)

        // Falls back to generic bin when formula has no keg-only binary.
        #expect(Shell.locateInHomebrew("mytool", formula: "other-formula", in: prefixes)?.path == armBin.path)

        // Ignores non-executable files.
        let nonExec = arm.appending(path: "bin/plain")
        try Data("not executable".utf8).write(to: nonExec)
        #expect(Shell.locateInHomebrew("plain", in: prefixes) == nil)
    }
}
