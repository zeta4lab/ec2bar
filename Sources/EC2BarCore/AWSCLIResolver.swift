import Foundation

public enum AWSCLIResolver {
    public static func defaultSearchPaths(
        homeDirectory: String = NSHomeDirectory(),
        environmentPath: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> [String] {
        var candidates = [
            "/opt/homebrew/bin/aws",
            "/usr/local/bin/aws",
            "\(homeDirectory)/.local/bin/aws",
            "/usr/bin/aws",
        ]

        if let environmentPath {
            for dir in environmentPath.split(separator: ":").map(String.init) where !dir.isEmpty {
                let candidate = URL(fileURLWithPath: dir).appendingPathComponent("aws").path
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates
    }

    public static func resolve(
        preferredPath: String = "",
        searchPaths: [String]? = nil,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let trimmed = preferredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return isExecutable(expanded) ? expanded : nil
        }

        let paths = searchPaths ?? defaultSearchPaths()
        for path in paths where isExecutable(path) {
            return path
        }
        return nil
    }
}
