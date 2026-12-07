import Foundation

/// Finds the `claude` and `codex` executables. An app started from Finder or at login gets a minimal
/// PATH (no Homebrew, no npm or nvm folders), so the usual install places are searched by name first,
/// then the inherited PATH. `claudePath` / `codexPath` in accounts.json override all of it.
public enum ExecutableLocator {
    /// Candidate paths in search order. `preferred` are tool-specific places checked first.
    public static func candidates(name: String, preferred: [String], home: String,
                                  environment: [String: String], fileManager: FileManager = .default) -> [String] {
        var dirs = preferred
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.npm-global/bin",
                 home + "/.volta/bin", home + "/.bun/bin", home + "/Library/pnpm", home + "/.yarn/bin"]
        // nvm keeps one bin folder per Node version; newest first.
        let nvm = home + "/.nvm/versions/node"
        if let versions = try? fileManager.contentsOfDirectory(atPath: nvm) {
            dirs += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(nvm)/\($0)/bin" }
        }
        if let path = environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        var seen = Set<String>()
        return dirs.map { $0 + "/" + name }.filter { seen.insert($0).inserted }
    }

    /// The override if it is executable, else the first executable candidate.
    public static func locate(name: String, override: String? = nil, preferred: [String] = [], home: String = NSHomeDirectory(),
                              environment: [String: String] = ProcessInfo.processInfo.environment,
                              fileManager: FileManager = .default) -> String? {
        if let override, !override.isEmpty {
            let path = override.hasPrefix("~/") ? home + override.dropFirst(1) : override
            if fileManager.isExecutableFile(atPath: path) { return path }
        }
        return candidates(name: name, preferred: preferred, home: home, environment: environment, fileManager: fileManager)
            .first { fileManager.isExecutableFile(atPath: $0) }
    }
}
