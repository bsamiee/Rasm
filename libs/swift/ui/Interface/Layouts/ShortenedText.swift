internal import Algorithms
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShortenedText: View {
    public struct Parts: Sendable {
        public static let path = Self { path in path.indices.dropFirst().filter { path[$0] != "/" && path[path.index(before: $0)] == "/" } }

        public static let qualifiedName = Self { name in
            let nesting: [Character: Int] = ["(": 1, "[": 1, "{": 1, "<": 1, ")": -1, "]": -1, "}": -1, ">": -1]
            let depths = name.reductions(0) { depth, character in depth + (nesting[character] ?? 0) }
            let isWhole = depths.last != 0 || depths.contains { $0 < 0 } || name.contains { "\"'`".contains($0) }
            return isWhole
                ? []
                : zip(name.indices, depths).compactMap { start, depth in
                    let scope = name[..<start]
                    let owner = ["::", "."].firstNonNil { separator in scope.hasSuffix(separator) ? scope.dropLast(separator.count).last : nil }
                    let isMember = depth == 0 && (name[start].isLetter || name[start] == "_") && owner.map { $0.isLetter || $0.isNumber || $0 == "_" || nesting[$0] == -1 } == true
                    return isMember ? start : nil
                }
        }

        private let starts: @Sendable (String) -> [String.Index]

        public init(starts: @escaping @Sendable (String) -> [String.Index]) { self.starts = starts }

        func endings(of value: String, limit: Int) -> [Substring] {
            let starts = self.starts(value)
            let count = min(max(0, limit), starts.count)
            return (0..<count).map { value[starts[($0 + 1) * starts.count / count - 1]...] }
        }
    }

    @Init(.public, label: "verbatim") private let value: String
    @Init(.public, default: Parts.path, label: "dropping") private let parts: Parts
    @Init(.public, default: 12, label: "choices") private let limit: Int
    @Init(.public, default: "…") private let omission: String
    @Init(.public, default: Text.TruncationMode.middle) private let truncation: Text.TruncationMode
    @Init(.public, default: 1) private let lineLimit: Int?

    public var body: some View {
        let endings = parts.endings(of: value, limit: limit)
        let full = Text(verbatim: value)
        ViewThatFits(in: .horizontal) {
            endings.isEmpty ? nil : full
            ForEach(endings.enumerated(), id: \.offset) { _, ending in Text(verbatim: "\(omission)\(ending)") }
            (endings.last.map { Text(verbatim: String($0)) } ?? full).truncationMode(truncation)
        }.lineLimit(lineLimit).help(full).accessibilityElement(children: .ignore).accessibilityLabel(full)
    }
}

public struct JoinedText: View {
    private struct Separator: TextAttribute {}

    private struct Renderer: TextRenderer {
        func draw(layout: Text.Layout, in context: inout GraphicsContext) { layout.forEach { line in line.trimming { run in run[Separator.self] != nil }.forEach { run in context.draw(run) } } }
    }

    private let text: Text

    public init(_ parts: some Collection<Text>, separator: String = "\u{00A0}· ") {
        let mark = Text(verbatim: separator).customAttribute(Separator())
        text = parts.dropFirst().reduce(parts.first ?? Text(verbatim: "")) { joined, part in Text("\(joined)\(mark)\(part)") }
    }

    public var body: some View { text.textRenderer(Renderer()) }
}
