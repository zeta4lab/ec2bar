import Foundation

public enum AWSProfileDiscovery {
    public static func discover(
        configURL: URL? = nil,
        credentialsURL: URL? = nil
    ) -> [AWSProfileInfo] {
        let awsDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".aws", isDirectory: true)
        let cfgURL = configURL ?? awsDir.appendingPathComponent("config")
        let credURL = credentialsURL ?? awsDir.appendingPathComponent("credentials")

        var regionsByProfile: [String: String] = [:]
        var names = Set<String>()

        if let configText = try? String(contentsOf: cfgURL, encoding: .utf8) {
            let parsed = parseINI(configText, stripProfilePrefix: true)
            for (name, kv) in parsed {
                names.insert(name)
                if let region = kv["region"], !region.isEmpty {
                    regionsByProfile[name] = region
                }
            }
        }

        if let credText = try? String(contentsOf: credURL, encoding: .utf8) {
            let parsed = parseINI(credText, stripProfilePrefix: false)
            for (name, kv) in parsed {
                names.insert(name)
                if regionsByProfile[name] == nil, let region = kv["region"], !region.isEmpty {
                    regionsByProfile[name] = region
                }
            }
        }

        return names
            .sorted { lhs, rhs in
                if lhs == "default" { return true }
                if rhs == "default" { return false }
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            .map { AWSProfileInfo(name: $0, region: regionsByProfile[$0]) }
    }

    static func parseINI(_ text: String, stripProfilePrefix: Bool) -> [String: [String: String]] {
        var sections: [String: [String: String]] = [:]
        var currentSection: String?

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                continue
            }

            if line.hasPrefix("["), line.hasSuffix("]") {
                let inner = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if stripProfilePrefix {
                    if inner == "default" {
                        currentSection = "default"
                    } else if inner.hasPrefix("profile ") {
                        let name = String(inner.dropFirst("profile ".count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        currentSection = name.isEmpty ? nil : name
                    } else {
                        // Ignore non-profile sections like [sso-session ...] or [services ...]
                        currentSection = nil
                    }
                } else {
                    currentSection = inner.isEmpty ? nil : inner
                }

                if let section = currentSection, sections[section] == nil {
                    sections[section] = [:]
                }
                continue
            }

            guard let section = currentSection,
                  let eqIdx = line.firstIndex(of: "=") else {
                continue
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                sections[section, default: [:]][key] = value
            }
        }

        return sections
    }
}
