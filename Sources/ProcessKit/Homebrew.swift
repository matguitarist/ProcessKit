import Foundation

extension Shell {
    /// Standard Homebrew installation prefixes (Apple silicon, then Intel).
    public static let homebrewPrefixes: [URL] = ["/opt/homebrew", "/usr/local"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// The Homebrew `brew` executable in `/opt/homebrew` or `/usr/local`, or nil if Homebrew isn't installed.
    public static func brewExecutable() -> URL? {
        brewExecutable(in: homebrewPrefixes)
    }

    /// Looks up `tool` in Homebrew (`/opt/homebrew`, then `/usr/local`). When `formula` is given, checks
    /// `<prefix>/opt/<formula>/bin/<tool>` (and `sbin`) first for keg-only formulae, then `<prefix>/bin`
    /// and `<prefix>/sbin`.
    public static func locateInHomebrew(_ tool: String, formula: String? = nil) -> URL? {
        locateInHomebrew(tool, formula: formula, in: homebrewPrefixes)
    }

    static func brewExecutable(in prefixes: [URL]) -> URL? {
        prefixes.lazy.map { $0.appending(path: "bin/brew") }.first(where: isExecutableFile)
    }

    static func locateInHomebrew(_ tool: String, formula: String? = nil, in prefixes: [URL]) -> URL? {
        guard !tool.isEmpty, !tool.contains("/") else { return nil }
        var candidates: [URL] = []
        if let formula, !formula.isEmpty, !formula.contains("/"), formula != ".", formula != ".." {
            for prefix in prefixes {
                candidates.append(prefix.appending(path: "opt/\(formula)/bin/\(tool)"))
                candidates.append(prefix.appending(path: "opt/\(formula)/sbin/\(tool)"))
            }
        }
        for prefix in prefixes {
            candidates.append(prefix.appending(path: "bin/\(tool)"))
            candidates.append(prefix.appending(path: "sbin/\(tool)"))
        }
        return candidates.first(where: isExecutableFile)
    }
}
