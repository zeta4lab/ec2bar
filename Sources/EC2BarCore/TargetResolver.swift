import Foundation

public enum TargetResolutionError: LocalizedError, Sendable, Equatable {
    case notFound(String)
    case ambiguous(query: String, matches: [String])

    public var errorDescription: String? {
        switch self {
        case .notFound(let query):
            return "등록된 EC2 타깃을 찾을 수 없습니다: \(query)"
        case .ambiguous(let query, let matches):
            return "타깃 이름 '\(query)'이(가) 여러 인스턴스와 일치합니다: \(matches.joined(separator: ", "))"
        }
    }
}

public enum TargetResolver {
    public static func resolve(
        query: String,
        in targets: [EC2Target]
    ) throws -> EC2Target {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TargetResolutionError.notFound(query)
        }

        if let uuid = UUID(uuidString: trimmed),
           let match = targets.first(where: { $0.id == uuid }) {
            return match
        }

        let byID = targets.filter { $0.instanceID == trimmed }
        if byID.count == 1 { return byID[0] }
        if byID.count > 1 {
            throw TargetResolutionError.ambiguous(
                query: trimmed,
                matches: byID.map { "\($0.displayName) (\($0.instanceID))" }
            )
        }

        let exactName = targets.filter { $0.name == trimmed }
        if exactName.count == 1 { return exactName[0] }
        if exactName.count > 1 {
            throw TargetResolutionError.ambiguous(
                query: trimmed,
                matches: exactName.map { "\($0.displayName) (\($0.instanceID))" }
            )
        }

        let ciName = targets.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if ciName.count == 1 { return ciName[0] }
        if ciName.count > 1 {
            throw TargetResolutionError.ambiguous(
                query: trimmed,
                matches: ciName.map { "\($0.displayName) (\($0.instanceID))" }
            )
        }

        throw TargetResolutionError.notFound(trimmed)
    }
}
