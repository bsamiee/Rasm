internal import Algorithms
internal import Color
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CodeDiagnostic: Hashable, Sendable {
    public enum Severity: CaseIterable, Comparable, Hashable, Sendable {
        case note
        case warning
        case error

        var symbolName: String {
            switch self {
            case .note: "info.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            }
        }

        func color(in palette: ResolvedPalette) -> PerceptualColor {
            switch self {
            case .note: palette[SyntaxRole.comment]
            case .warning: palette[ColorToken.diagnosticWarning]
            case .error: palette[ColorToken.diagnosticError]
            }
        }
    }

    public var range: NSRange
    public var severity: Severity
    public var message: String
}

struct CodeDiagnosticIndex: Equatable, Sendable {
    let ordered: [CodeDiagnostic]
    let severity: [Int: CodeDiagnostic.Severity]
    private let reaches: [Int]

    init(_ diagnostics: [CodeDiagnostic] = [], in lines: CodeLineIndex = .init()) {
        ordered = diagnostics.compactMap { diagnostic in
            diagnostic.range.clamped(in: lines.utf16Length).map { range in CodeDiagnostic(range: range, severity: diagnostic.severity, message: diagnostic.message) }
        }.sorted { left, right in left.range.location < right.range.location }
        severity = Dictionary(ordered.lazy.map { diagnostic in (lines.lineIndex(atUTF16Offset: diagnostic.range.location), diagnostic.severity) }, uniquingKeysWith: max)
        reaches = ordered.map(\.range.upperBound).reductions { reach, end in max(reach, end) }
    }

    func translated(by edit: EditorSourceEdit, in lines: CodeLineIndex) -> Self {
        Self(ordered.map { diagnostic in CodeDiagnostic(range: edit.translate(diagnostic.range), severity: diagnostic.severity, message: diagnostic.message) }, in: lines)
    }

    func overlapping(_ range: Range<Int>, includesEnd: Bool = false) -> [CodeDiagnostic] {
        let start = reaches.partitioningIndex { reach in reach >= range.lowerBound }
        return ordered[start...].prefix { diagnostic in diagnostic.range.location < range.upperBound || (includesEnd || range.isEmpty) && diagnostic.range.location == range.upperBound }.filter {
            diagnostic in diagnostic.range.upperBound > range.lowerBound || diagnostic.range.location == range.lowerBound
        }
    }
}
