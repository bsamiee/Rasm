internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortenedText: View {
    public struct Parts: Sendable {
        public static let path = Self { path in path.indices.dropFirst().filter { path[path.index(before: $0)] == "/" } }

        public static let qualifiedName = Self { name in
            let nesting: [Character: Int] = ["(": 1, "[": 1, "{": 1, "<": 1, ")": -1, "]": -1, "}": -1, ">": -1]
            let depths = name.reductions(0) { depth, character in depth + (nesting[character] ?? 0) }
            let isWhole = depths.last != 0 || depths.contains { $0 < 0 } || name.contains("\"")
            let members = zip(name.indices, depths).filter { start, depth in
                let scope = name[..<start]
                let owner = ["::", "."].firstNonNil { separator in scope.hasSuffix(separator) ? scope.dropLast(separator.count).last : nil }
                return depth == 0 && (name[start].isLetter || name[start] == "_") && owner.map { $0.isLetter || $0.isNumber || $0 == "_" || nesting[$0] == -1 } == true
            }
            return isWhole ? [] : members.map(\.0)
        }

        private let starts: @Sendable (String) -> [String.Index]

        public init(starts: @escaping @Sendable (String) -> [String.Index]) { self.starts = starts }

        func endings(of value: String, limit: Int) -> [Substring] {
            let starts = self.starts(value)
            let count = min(max(0, limit), starts.count)
            return (0..<count).map { value[starts[($0 + 1) * starts.count / count - 1]...] }
        }
    }

    private let value: String
    private let parts: Parts
    private let limit: Int

    public init(verbatim value: String, dropping parts: Parts = .path, choices limit: Int = 12) {
        self.value = value
        self.parts = parts
        self.limit = limit
    }

    public var body: some View {
        let endings = parts.endings(of: value, limit: limit)
        ViewThatFits(in: .horizontal) {
            Text(verbatim: value)
            ForEach(Array(endings.enumerated()), id: \.offset) { _, ending in Text(verbatim: "…\(ending)") }
            Text(verbatim: String(endings.last ?? value[...])).truncationMode(.middle)
        }.lineLimit(1).help(Text(verbatim: value)).accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: value))
    }
}
