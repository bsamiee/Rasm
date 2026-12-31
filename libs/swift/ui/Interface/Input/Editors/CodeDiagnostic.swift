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
    private let reaches: [Int]

    init(_ diagnostics: [CodeDiagnostic] = [], in length: Int = 0) {
        ordered = diagnostics.compactMap { diagnostic in
            diagnostic.range.clamped(in: length).map { range in CodeDiagnostic(range: range, severity: diagnostic.severity, message: diagnostic.message) }
        }.sorted { left, right in left.range.location < right.range.location }
        reaches = ordered.map(\.range.upperBound).reductions { reach, end in max(reach, end) }
    }

    func translated(by edit: EditorSourceEdit, in length: Int) -> Self {
        Self(ordered.map { diagnostic in CodeDiagnostic(range: edit.translate(diagnostic.range), severity: diagnostic.severity, message: diagnostic.message) }, in: length)
    }

    func overlapping(_ range: Range<Int>) -> [CodeDiagnostic] {
        let start = reaches.partitioningIndex { reach in reach >= range.lowerBound }
        return ordered[start...].prefix { diagnostic in diagnostic.range.location < max(range.upperBound, range.lowerBound + 1) }.filter { diagnostic in
            diagnostic.range.upperBound > range.lowerBound || diagnostic.range.location == range.lowerBound
        }
    }

    func severity(on line: Int, in lines: CodeLineIndex) -> CodeDiagnostic.Severity? {
        let range = lines.lineRange(forLine: line)
        return overlapping(range.lowerBound..<range.upperBound).filter { diagnostic in lines.lineIndex(atUTF16Offset: diagnostic.range.location) == line }.map(\.severity).max()
    }
}
