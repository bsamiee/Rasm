internal import Algorithms
internal import AppKit
public import Foundation
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

public enum CodeEditingCommand: Hashable, Sendable {
    case moveLinesUp
    case moveLinesDown
    case indentLines
    case outdentLines
    case toggleFold
    case unfoldAll
}

// --- [MODELS] --------------------------------------------------------------------------

@Observable @MainActor public final class EditorDocument: Identifiable {
    public enum Content: Equatable, Sendable {
        case source(String)
        case attributed(AttributedString)

        public var string: String {
            switch self {
            case .source(let source): source
            case .attributed(let text): String(text.characters)
            }
        }

        var isAttributed: Bool {
            switch self {
            case .source: false
            case .attributed: true
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.source(let lhs), .source(let rhs)): lhs.utf16.elementsEqual(rhs.utf16)
            case (.attributed(let lhs), .attributed(let rhs)): lhs == rhs && String(lhs.characters).utf16.elementsEqual(String(rhs.characters).utf16)
            default: false
            }
        }
    }

    // --- [STATE]

    public nonisolated let id = UUID()
    public private(set) var content: Content
    public let undoManager = UndoManager()
    private(set) var revision = 0

    @ObservationIgnored private let sessions = NSHashTable<EditorSession>.weakObjects()

    public init(_ content: Content) {
        self.content = content
        undoManager.groupsByEvent = false
    }

    public func replace(with content: Content) {
        switch self.content {
        case content: break
        default:
            undoManager.removeAllActions()
            self.content = content
            revision += 1
            sessions.allObjects.forEach { session in session.resetAfterReplacement() }
        }
    }

    func attach(_ session: EditorSession) { sessions.add(session) }

    // --- [EDITS]

    private enum UndoEdit {
        case source(NSRange, String)
        case content(Content)
    }

    func commit(_ content: Content, selection: EditorSession.Position, in session: EditorSession, at revision: Int, actionName: String? = nil) {
        switch self.revision {
        case revision where self.content != content: restore(content: content, position: selection, in: session, actionName: actionName)
        case revision where session.position != selection: session.position = selection
        default: break
        }
    }

    private func restore(content: Content, position: EditorSession.Position?, in session: EditorSession?, actionName: String?) {
        let before = self.content.string
        let after = content.string
        let edit = DocumentEdit(from: before, to: after)
        let inverse: UndoEdit =
            switch (self.content, content) {
            case (.source, .source): .source(edit.inserted, (before as NSString).substring(with: edit.removed))
            default: .content(self.content)
            }
        let previous = session?.position
        do {
            let opensGroup = undoManager.groupingLevel == 0
            if opensGroup { undoManager.beginUndoGrouping() }
            defer { if opensGroup { undoManager.endUndoGrouping() } }
            undoManager.registerUndo(withTarget: self) { [weak session] document in
                let previousContent: Content =
                    switch inverse {
                    case .source(let range, let text): .source((document.content.string as NSString).replacingCharacters(in: range, with: text))
                    case .content(let content): content
                    }
                document.restore(content: previousContent, position: previous, in: session, actionName: actionName)
            }
            if let actionName { undoManager.setActionName(actionName) }
        }
        self.content = content
        revision += 1
        let panes = sessions.allObjects
        let lineIndex = panes.contains { $0 !== session && !$0.folds.isEmpty } ? CodeLineIndex(text: after) : nil
        panes.forEach { pane in
            switch (pane === session, position) {
            case (true, let position?): pane.position = position
            default: pane.translate(edit, in: after, lineIndex: lineIndex)
            }
        }
    }
}

@Observable @MainActor public final class EditorSession {
    struct Position: Equatable {
        var selections = [NSRange(location: 0, length: 0)]
        var folds = Set<Range<Int>>()
        var typing: AttributeContainer?

        func selecting(_ ranges: [NSRange], in text: String) -> Self {
            let source = text as NSString
            let normalized = ranges.compactMap { range -> NSRange? in
                switch range.location {
                case NSNotFound: return nil
                default:
                    let start = min(max(0, range.location), source.length)
                    let length = min(max(0, range.length), source.length - start)
                    let characters = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: length))
                    return length == 0 ? NSRange(location: characters.location, length: 0) : characters
                }
            }
            let spans = RangeSet(normalized.lazy.filter { $0.length > 0 }.map { $0.location..<$0.upperBound })
            let carets = normalized.lazy.filter { $0.length == 0 && !spans.contains($0.location) }.uniqued()
            let ordered = (spans.ranges.map(NSRange.init) + carets).sorted { first, next in first.location < next.location }
            let selection = ordered.isEmpty ? Self().selections : ordered
            return Self(selections: selection, folds: folds, typing: selection == selections ? typing : nil)
        }
    }

    struct Presentation: Equatable {
        let revision: Int
        let position: Position
    }

    // --- [STATE]

    public let document: EditorDocument
    var position = Position()
    var hasActiveInput = false

    @ObservationIgnored var scrollOrigin = CGPoint.zero
    @ObservationIgnored var affinity: NSSelectionAffinity = .downstream

    public var selectedRanges: [NSRange] { position.selections }
    var folds: Set<Range<Int>> { position.folds }
    var presentation: Presentation { Presentation(revision: document.revision, position: position) }

    public init(document: EditorDocument) {
        self.document = document
        document.attach(self)
    }

    public func select(_ ranges: [NSRange]) { position = position.selecting(ranges, in: document.content.string) }

    fileprivate func resetAfterReplacement() { position = Position(selections: selectedRanges).selecting(selectedRanges, in: document.content.string) }

    fileprivate func translate(_ edit: DocumentEdit, in source: String, lineIndex: CodeLineIndex?) {
        let nextFolds = lineIndex.map { index in index.completeLineFolds(folds.translated(by: edit.delta, replacing: edit.removed)) } ?? []
        position = Position(selections: selectedRanges, folds: nextFolds, typing: position.typing).selecting(selectedRanges.map(edit.translate), in: source)
    }

    // --- [COMMANDS]

    func unfold(_ range: Range<Int>) { position.folds = folds.subtracting([range]) }

    public func perform(_ command: CodeEditingCommand, tabWidth: Int = 4) {
        switch (hasActiveInput, document.content) {
        case (true, _), (_, .attributed): break
        case (false, .source(let text)):
            let lines = CodeLineIndex(text: text)
            switch command {
            case .unfoldAll: position.folds = []
            case .toggleFold:
                let selectedLines = lines.covering(selectedRanges)
                let selected = Set(
                    selectedLines.ranges.compactMap { block -> Range<Int>? in
                        switch block.count {
                        case 1:
                            let end = lines.lineRange(forLine: block.lowerBound).upperBound
                            return folds.filter { fold in fold.lowerBound == end }.max { first, next in first.upperBound < next.upperBound }
                        default:
                            let start = lines.lineStarts[block.lowerBound + 1]
                            let end = lines.lineRange(forLine: block.upperBound - 1).upperBound
                            return start < end ? start..<end : nil
                        }
                    })
                let nextFolds = folds.symmetricDifference(selected)
                let selections = selectedRanges.map { range in
                    nextFolds.lazy.filter { $0.contains(range.location) }.map(\.lowerBound).min().map { start in NSRange(location: max(0, start - 1), length: 0) } ?? range
                }
                position = Position(selections: selectedRanges, folds: nextFolds, typing: position.typing).selecting(selections, in: text)
            case .moveLinesUp, .moveLinesDown:
                let changed = lines.moving(lines.covering(selectedRanges), down: command == .moveLinesDown, in: text, selections: selectedRanges, folds: folds)
                document.commit(
                    .source(changed.text), selection: Position(selections: changed.selections, folds: changed.folds), in: self, at: document.revision,
                    actionName: String(localized: "Move Lines", bundle: .module))
            case .indentLines, .outdentLines:
                let source = text as NSString
                let width = max(1, tabWidth)
                let edits = lines.covering(selectedRanges).ranges.joined().map { line -> (range: NSRange, replacement: String) in
                    let range = lines.lineRange(forLine: line)
                    switch command {
                    case .indentLines: return (NSRange(location: range.location, length: 0), "\t")
                    default:
                        let prefix = source.substring(with: NSRange(location: range.location, length: min(range.length, width))).utf16
                        let count = prefix.first == 9 ? 1 : prefix.prefix { $0 == 32 }.count
                        return (NSRange(location: range.location, length: count), "")
                    }
                }
                let starts = [0] + edits.dropLast().map(\.range.upperBound)
                let pieces = zip(starts, edits).map { start, edit in source.substring(with: NSRange(start..<edit.range.location)) + edit.replacement }
                let next = pieces.joined() + source.substring(from: edits.last?.range.upperBound ?? 0)
                let deltas = Array(edits.reductions(0) { shift, edit in shift + edit.replacement.utf16.count - edit.range.length })
                let offset = { (offset: Int, leading: Bool) in
                    let index = edits.partitioningIndex { edit in leading ? edit.range.location >= offset : edit.range.location > offset } - 1
                    switch index {
                    case ..<0: return offset
                    default:
                        let edit = edits[index]
                        return movedOffset(offset, by: deltas[index + 1] - deltas[index], replacing: edit.range) + deltas[index]
                    }
                }
                let nextSelections = selectedRanges.map { range in NSRange(offset(range.location, false)..<offset(range.upperBound, false)) }
                let nextFolds = Set(
                    folds.compactMap { fold -> Range<Int>? in
                        let start = offset(fold.lowerBound, true)
                        let end = offset(fold.upperBound, true)
                        return start < end ? start..<end : nil
                    })
                let actionName = command == .indentLines ? String(localized: "Indent Lines", bundle: .module) : String(localized: "Outdent Lines", bundle: .module)
                document.commit(.source(next), selection: Position(selections: nextSelections, folds: nextFolds), in: self, at: document.revision, actionName: actionName)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct DocumentEdit {
    let removed: NSRange
    let inserted: NSRange

    init(from before: String, to after: String) {
        let beforeLength = before.utf16.count
        let afterLength = after.utf16.count
        func sharedLength(_ left: some Sequence<Unicode.Scalar>, _ right: some Sequence<Unicode.Scalar>) -> Int {
            zip(left, right).lazy.prefix(while: ==).reduce(0) { length, pair in length + pair.0.utf16.count }
        }

        let prefix = sharedLength(before.unicodeScalars, after.unicodeScalars)
        let remaining = min(beforeLength, afterLength) - prefix
        let suffix = min(remaining, sharedLength(before.unicodeScalars.reversed().prefix(remaining), after.unicodeScalars.reversed()))
        removed = NSRange(prefix..<(beforeLength - suffix))
        inserted = NSRange(prefix..<(afterLength - suffix))
    }

    var delta: Int { inserted.length - removed.length }

    func translate(_ range: NSRange) -> NSRange {
        let start = movedOffset(range.location, by: delta, replacing: removed)
        let end = movedOffset(range.upperBound, by: delta, replacing: removed)
        return NSRange(start..<end)
    }
}

private func movedOffset(_ offset: Int, by delta: Int, replacing range: NSRange) -> Int {
    switch offset {
    case ..<range.location: offset
    case range.location..<range.upperBound: range.location
    default: offset + delta
    }
}

extension Set<Range<Int>> {
    func translated(by delta: Int, replacing range: NSRange) -> Self {
        Self(
            compactMap { fold in
                let start = movedOffset(fold.lowerBound, by: delta, replacing: range)
                let end = movedOffset(fold.upperBound, by: delta, replacing: range)
                return start < end ? start..<end : nil
            })
    }
}
