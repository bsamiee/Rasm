internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
internal import MemberwiseInit
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

public enum CodeEditingCommand: Hashable, Sendable {
    case moveLinesUp
    case moveLinesDown
    case indentLines
    case outdentLines
    case toggleFold
    case unfoldAll
    case nextProblem
    case previousProblem
}

public enum Indentation: Hashable, Sendable {
    case automatic
    case tabs
    case spaces(Int)

    func unit(in text: String) -> String {
        switch self {
        case .tabs: "\t"
        case .spaces(let count): String(repeating: " ", count: max(1, count))
        case .automatic: text.range(of: #"(?m)^(\t| {2,8})(?=\S)"#, options: .regularExpression).map { range in String(text[range]) } ?? "\t"
        }
    }

    func newline(after line: String, in text: String) -> String {
        let deepens = line.last { character in !character.isWhitespace }.map("{[(".contains) ?? false
        return "\n" + line.prefix { character in character == " " || character == "\t" } + (deepens ? unit(in: text) : "")
    }
}

@MemberwiseInit(.public) public struct EditorDocumentVersion: Hashable, Sendable {
    public let documentID: UUID
    public let lineage: UInt64
    public let revision: Int

    public func isSameLineage(as other: Self) -> Bool { documentID == other.documentID && lineage == other.lineage }
}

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

struct EditorDocumentDelta {
    let from: EditorDocumentVersion
    let to: EditorDocumentVersion
    let edit: EditorSourceEdit
}

@Observable @MainActor public final class EditorDocument: Identifiable {
    @MainActor private final class UndoStep {
        weak var session: EditorSession?
        let position: EditorSession.Position?
        let actionName: String?
        var edit: EditorSourceEdit

        init(session: EditorSession?, actionName: String?, edit: EditorSourceEdit) {
            self.session = session
            position = session?.position
            self.actionName = actionName
            self.edit = edit
        }
    }

    public nonisolated let id = UUID()
    public private(set) var text: String
    public var diagnostics: [CodeDiagnostic] = []
    public let undoManager = UndoManager()
    public private(set) var lineage: UInt64 = 0
    public private(set) var revision = 0

    @ObservationIgnored private(set) var lineIndex: CodeLineIndex
    @ObservationIgnored private(set) var lastDelta: EditorDocumentDelta?
    @ObservationIgnored private var typing: UndoStep?
    @ObservationIgnored private let sessions = NSHashTable<EditorSession>.weakObjects()

    public init(_ text: String = "") {
        self.text = text
        lineIndex = CodeLineIndex(text: text)
        undoManager.groupsByEvent = false
    }

    public var version: EditorDocumentVersion { EditorDocumentVersion(documentID: id, lineage: lineage, revision: revision) }
    var hasActiveInput: Bool { sessions.allObjects.contains(where: \.hasActiveInput) }

    public func replace(with text: String) {
        switch text.hasSameBytes(as: self.text) {
        case false:
            undoManager.removeAllActions()
            (typing, lastDelta, diagnostics) = (nil, nil, [])
            self.text = text
            lineage &+= 1
            revision += 1
            lineIndex = CodeLineIndex(text: text)
            sessions.allObjects.forEach { session in session.resetAfterReplacement() }
        case true: ()
        }
    }

    func attach(_ session: EditorSession) { sessions.add(session) }

    func endTyping() { typing = nil }

    func commit(
        _ text: String, edit: EditorSourceEdit?, selection: EditorSession.Position, in session: EditorSession, at expected: EditorDocumentVersion, actionName: String? = nil, isTyping: Bool = false,
        lines: CodeLineIndex? = nil
    ) {
        let stated = edit.flatMap { edit in edit.isEmpty ? nil : edit }
        let change = stated ?? (text.hasSameBytes(as: self.text) ? nil : EditorSourceEdit(from: self.text, to: text))
        switch (version == expected, change) {
        case (true, let change?): apply(change, giving: text, position: selection, in: session, actionName: actionName, isTyping: isTyping, lines: lines)
        case (true, nil): session.position = selection
        case (false, _): ()
        }
    }

    private func apply(
        _ edit: EditorSourceEdit, giving after: String, position: EditorSession.Position?, in session: EditorSession?, actionName: String?, isTyping: Bool = false, lines: CodeLineIndex? = nil
    ) {
        let reverse = edit.inverted(in: text)
        let isKey = actionName == nil && !undoManager.isUndoing && !undoManager.isRedoing && (isTyping || edit.isOneCharacter(over: reverse))
        let joined = isKey ? typing.flatMap { step in step.session === session ? reverse.joined(to: step.edit) : nil } : nil
        switch joined {
        case let joined?: typing?.edit = joined
        case nil:
            let step = UndoStep(session: session, actionName: isKey ? String(localized: LocalizedStringResource.typing) : actionName, edit: reverse)
            registerUndo(of: step)
            typing = isKey ? step : nil
        }
        typing = edit.breaksLine ? nil : typing
        let previous = version
        text = after
        revision += 1
        lineIndex = lines ?? lineIndex.applying(edit, to: after as NSString)
        lastDelta = EditorDocumentDelta(from: previous, to: version, edit: edit)
        diagnostics = diagnostics.map { diagnostic in
            var moved = diagnostic
            moved.range = edit.translate(diagnostic.range)
            return moved
        }
        sessions.allObjects.forEach { pane in
            pane.scrollPosition = pane.scrollPosition.map { place in .init(offset: edit.translate(NSRange(location: place.offset, length: 0)).location, distance: place.distance, x: place.x) }
            switch (pane === session, position) {
            case (true, let position?): pane.position = position
            default: pane.position = pane.position.translating(edit, in: after, lineIndex: pane.folds.isEmpty ? nil : lineIndex)
            }
        }
    }

    private func registerUndo(of step: UndoStep) {
        let register = { [undoManager] in
            undoManager.registerUndo(withTarget: self) { document in
                document.apply(step.edit, giving: step.edit.applying(to: document.text), position: step.position, in: step.session, actionName: step.actionName)
            }
            step.actionName.map(undoManager.setActionName)
        }
        switch undoManager.groupingLevel {
        case 0:
            undoManager.beginUndoGrouping()
            register()
            undoManager.endUndoGrouping()
        default: register()
        }
    }
}

@Observable @MainActor public final class EditorSession {
    struct Position: Equatable {
        var selections = [NSRange(location: 0, length: 0)]
        var folds = Set<Range<Int>>()
        var affinity: NSSelectionAffinity = .downstream

        func selecting(_ ranges: [NSRange], in text: String, affinity: NSSelectionAffinity? = nil) -> Self {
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
            return Self(selections: selection, folds: folds, affinity: affinity ?? self.affinity)
        }

        func translating(_ edit: EditorSourceEdit, in text: String, lineIndex: CodeLineIndex?, selectionStart: EditorSourceEdit.InsertionAffinity = .after) -> Self {
            let ranges = selections.map { edit.translate($0, start: $0.length > 0 ? selectionStart : .after) }
            let nextFolds = lineIndex.map { $0.completeLineFolds(edit.translate(folds)) } ?? []
            return Self(selections: selections, folds: nextFolds, affinity: affinity).selecting(ranges, in: text)
        }
    }

    struct Presentation: Equatable {
        let version: EditorDocumentVersion
        let position: Position
        let diagnostics: [CodeDiagnostic]
        let reveals: Int
    }

    struct ScrollPosition: Equatable {
        let offset: Int
        let distance: CGFloat
        let x: CGFloat
    }

    public let document: EditorDocument
    var position = Position()
    var hasActiveInput = false

    private var reveals = 0

    @ObservationIgnored private var revealed = 0
    @ObservationIgnored var scrollPosition: ScrollPosition?

    public init(document: EditorDocument) {
        self.document = document
        document.attach(self)
    }

    public var selectedRanges: [NSRange] { position.selections }
    var folds: Set<Range<Int>> { position.folds }
    var presentation: Presentation { Presentation(version: document.version, position: position, diagnostics: document.diagnostics, reveals: reveals) }

    public func select(_ ranges: [NSRange], scrolls: Bool = false) {
        let next = position.selecting(ranges, in: document.text)
        let open = scrolls ? folds.filter { fold in !next.selections.contains { range in fold.contains(range.location) } } : folds
        position = Position(selections: next.selections, folds: open, affinity: next.affinity)
        reveals += scrolls ? 1 : 0
    }

    func takeReveal() -> NSRange? { exchange(&revealed, with: reveals) == reveals ? nil : selectedRanges.first }

    fileprivate func resetAfterReplacement() { position = Position(selections: selectedRanges, affinity: position.affinity).selecting(selectedRanges, in: document.text) }

    func unfold(_ range: Range<Int>) { position.folds = folds.subtracting([range]) }

    func replace(_ edit: EditorSourceEdit, at version: EditorDocumentVersion, selectionStart: EditorSourceEdit.InsertionAffinity, actionName: String) -> String? {
        switch document.version {
        case version where !document.hasActiveInput:
            let text = edit.applying(to: document.text)
            let lines = document.lineIndex.applying(edit, to: text as NSString)
            let selection = position.translating(edit, in: text, lineIndex: lines, selectionStart: selectionStart)
            document.commit(text, edit: edit, selection: selection, in: self, at: version, actionName: actionName, lines: lines)
            return text
        default: return nil
        }
    }

    public func perform(_ command: CodeEditingCommand, indentation: Indentation = .automatic, tabWidth: Int = 4) {
        switch document.hasActiveInput {
        case true: ()
        case false:
            let (text, lines) = (document.text, document.lineIndex)
            switch command {
            case .unfoldAll: position.folds = []
            case .nextProblem, .previousProblem:
                let problems = document.diagnostics.map(\.range).sorted { first, next in first.location < next.location }
                let caret = selectedRanges.first?.location ?? 0
                let next = command == .nextProblem ? problems.first { range in range.location > caret } ?? problems.first : problems.last { range in range.location < caret } ?? problems.last
                select(next.map { range in [range] } ?? selectedRanges, scrolls: next != nil)
            case .toggleFold:
                let selectedLines = lines.covering(selectedRanges)
                let selected = Set(
                    selectedLines.ranges.compactMap { block -> Range<Int>? in
                        switch block.count {
                        case 1:
                            let end = lines.lineRange(forLine: block.lowerBound).upperBound
                            return folds.filter { fold in fold.lowerBound == end }.max { first, next in first.upperBound < next.upperBound }
                        default:
                            let start = lines.lineStart(forLine: block.lowerBound + 1)
                            let end = lines.lineRange(forLine: block.upperBound - 1).upperBound
                            return start < end ? start..<end : nil
                        }
                    })
                let nextFolds = folds.symmetricDifference(selected)
                let selections = selectedRanges.map { range in
                    nextFolds.lazy.filter { $0.contains(range.location) }.map(\.lowerBound).min().map { start in NSRange(location: max(0, start - 1), length: 0) } ?? range
                }
                position = Position(selections: selectedRanges, folds: nextFolds, affinity: position.affinity).selecting(selections, in: text)
            case .moveLinesUp, .moveLinesDown:
                let changed = lines.moving(lines.covering(selectedRanges), down: command == .moveLinesDown, in: text, selections: selectedRanges, folds: folds)
                document.commit(
                    changed.text, edit: changed.edit, selection: Position(selections: changed.selections, folds: changed.folds, affinity: position.affinity), in: self, at: document.version,
                    actionName: String(localized: LocalizedStringResource.moveLines))
                reveals += 1
            case .indentLines, .outdentLines:
                let source = text as NSString
                let unit = indentation.unit(in: text)
                let width = unit == "\t" ? max(1, tabWidth) : unit.count
                let replacements = lines.covering(selectedRanges).ranges.joined().compactMap { line -> EditorSourceEdit.Replacement? in
                    let range = lines.lineRange(forLine: line)
                    switch command {
                    case .indentLines: return .init(range: NSRange(location: range.location, length: 0), text: unit)
                    default:
                        let prefix = (range.location..<(range.location + min(range.length, width))).lazy.map(source.character(at:))
                        let count = prefix.first == 9 ? 1 : prefix.prefix { $0 == 32 }.count
                        return count > 0 ? .init(range: NSRange(location: range.location, length: count), text: "") : nil
                    }
                }
                let edit = EditorSourceEdit(replacements)
                let selection = Position(selections: selectedRanges.map(edit.translate), folds: edit.translate(folds, affinity: .before), affinity: position.affinity)
                let actionName = command == .indentLines ? String(localized: LocalizedStringResource.indentLines) : String(localized: LocalizedStringResource.outdentLines)
                document.commit(edit.applying(to: text), edit: edit, selection: selection, in: self, at: document.version, actionName: actionName)
            }
        }
    }
}

struct EditorSourceEdit {
    enum InsertionAffinity { case before, after }

    struct Replacement {
        let range: NSRange
        let text: String
    }

    private struct Change {
        let replacement: Replacement
        let inserted: NSRange
    }

    private let changes: [Change]
    let breaksLine: Bool

    init(_ replacements: [Replacement]) {
        let shifts = replacements.reductions(0) { shift, replacement in shift + replacement.text.utf16.count - replacement.range.length }
        changes = zip(replacements, shifts).map { replacement, shift in
            Change(replacement: replacement, inserted: NSRange(location: replacement.range.location + shift, length: replacement.text.utf16.count))
        }
        breaksLine = replacements.contains { replacement in replacement.text.utf8.contains { byte in byte == 10 || byte == 13 } }
    }

    init(from before: String, to after: String) {
        let beforeLength = before.utf16.count
        let afterLength = after.utf16.count
        func sharedLength(_ left: some Sequence<Unicode.Scalar>, _ right: some Sequence<Unicode.Scalar>) -> Int {
            zip(left, right).lazy.prefix(while: ==).reduce(0) { length, pair in length + pair.0.utf16.count }
        }

        let prefix = sharedLength(before.unicodeScalars, after.unicodeScalars)
        let remaining = min(beforeLength, afterLength) - prefix
        let suffix = min(remaining, sharedLength(before.unicodeScalars.reversed().prefix(remaining), after.unicodeScalars.reversed()))
        let removed = NSRange(prefix..<(beforeLength - suffix))
        let inserted = NSRange(prefix..<(afterLength - suffix))
        self.init(removed.length == 0 && inserted.length == 0 ? [] : [Replacement(range: removed, text: (after as NSString).substring(with: inserted))])
    }

    var isEmpty: Bool { changes.isEmpty }

    var changeCount: Int { changes.count }

    var totalUTF16Delta: Int { changes.reduce(0) { sum, change in sum + change.inserted.length - change.replacement.range.length } }

    private var sole: Replacement? { changes.count == 1 ? changes.first?.replacement : nil }

    func isOneCharacter(over inverse: Self) -> Bool { sole.flatMap { change in inverse.sole.map { removed in change.text.count + removed.text.count == 1 } } ?? false }

    func joined(to earlier: Self) -> Self? {
        switch (sole, earlier.sole) {
        case (let next?, let last?) where next.text.isEmpty && last.range.length > 0 && next.range.length > 0 && next.range.location == last.range.upperBound:
            Self([Replacement(range: NSUnionRange(last.range, next.range), text: last.text)])
        case (let next?, let last?) where next.range.length == 0 && last.range.length == 0 && next.range.location + next.text.utf16.count == last.range.location:
            Self([Replacement(range: next.range, text: next.text + last.text)])
        default: nil
        }
    }

    // --- [APPLICATION]

    func applying(to text: String) -> String {
        let source = text as NSString
        switch changes.count {
        case 0: return text
        case 1:
            let replacement = changes[0].replacement
            return source.replacingCharacters(in: replacement.range, with: replacement.text)
        default:
            let starts = [0] + changes.dropLast().map(\.replacement.range.upperBound)
            let pieces = zip(starts, changes).map { start, change in source.substring(with: NSRange(start..<change.replacement.range.location)) + change.replacement.text }
            return pieces.joined() + source.substring(from: changes.last?.replacement.range.upperBound ?? 0)
        }
    }

    func inverted(in text: String) -> Self {
        let source = text as NSString
        return Self(changes.map { change in Replacement(range: change.inserted, text: source.substring(with: change.replacement.range)) })
    }

    @MainActor func apply(to storage: NSTextStorage) -> Bool {
        let isValid = !changes.isEmpty && changes.allSatisfy { change in change.replacement.range.location >= 0 && change.replacement.range.upperBound <= storage.length }
        (isValid ? changes : []).reversed().forEach { change in storage.replaceCharacters(in: change.replacement.range, with: change.replacement.text) }
        return isValid
    }

    func matchesInsertedSlices(in storage: NSString) -> Bool {
        changes.allSatisfy { change in
            change.inserted.location >= 0 && change.inserted.upperBound <= storage.length && storage.substring(with: change.inserted).utf16.elementsEqual(change.replacement.text.utf16)
        }
    }

    // --- [TRANSLATION]

    func translate(_ range: NSRange) -> NSRange { translate(range, start: .after) }

    func translate(_ range: NSRange, start: InsertionAffinity) -> NSRange { NSRange(offset(range.lowerBound, affinity: start)..<offset(range.upperBound, affinity: .after)) }

    func translate(_ folds: Set<Range<Int>>, affinity: InsertionAffinity = .after) -> Set<Range<Int>> {
        Set(
            folds.compactMap { fold in
                let start = offset(fold.lowerBound, affinity: affinity)
                let end = offset(fold.upperBound, affinity: affinity)
                return start < end ? start..<end : nil
            })
    }

    private func offset(_ offset: Int, affinity: InsertionAffinity) -> Int {
        let index = changes.partitioningIndex { change in
            let start = change.replacement.range.location
            return affinity == .before ? start >= offset : start > offset
        }
        switch changes.prefix(index).last {
        case let change?:
            let removed = change.replacement.range
            return offset < removed.upperBound ? change.inserted.location : offset + change.inserted.upperBound - removed.upperBound
        case nil: return offset
        }
    }

    func following(_ range: NSRange, documentLength: Int) -> NSRange? {
        let grown = translate(range)
        return breaksLine ? shiftedUntouchedRange(range, documentLength: documentLength) : grown.length > 0 && grown.upperBound <= documentLength ? grown : nil
    }

    private func shiftedUntouchedRange(_ range: NSRange, documentLength: Int) -> NSRange? {
        let index = changes.partitioningIndex { change in change.replacement.range.upperBound > range.location }
        let overlaps = index < changes.count && changes[index].replacement.range.location < range.upperBound
        let shift = changes.prefix(index).last.map { change in change.inserted.upperBound - change.replacement.range.upperBound } ?? 0
        let next = NSRange(location: range.location + shift, length: range.length)
        return !overlaps && next.location >= 0 && next.upperBound <= documentLength ? next : nil
    }

    var insertedSpan: Range<Int> { changes.first.flatMap { first in changes.last.map { last in first.inserted.lowerBound..<last.inserted.upperBound } } ?? 0..<0 }

    func localizedGroups(in index: CodeLineIndex) -> [(oldRange: Range<Int>, newRange: Range<Int>, delta: Int)] {
        changes.reduce(into: [(oldRange: Range<Int>, newRange: Range<Int>, delta: Int)]()) { groups, change in
            let old = change.replacement.range.lowerBound..<change.replacement.range.upperBound
            let inserted = change.inserted.lowerBound..<change.inserted.upperBound
            let delta = inserted.count - old.count
            switch groups.last {
            case let last? where index.lineIndex(atUTF16Offset: old.lowerBound) <= index.lineIndex(atUTF16Offset: last.oldRange.upperBound) + 3:
                groups[groups.count - 1] = (oldRange: last.oldRange.lowerBound..<old.upperBound, newRange: last.newRange.lowerBound..<inserted.upperBound, delta: last.delta + delta)
            default: groups.append((oldRange: old, newRange: inserted, delta: delta))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

private func movedOffset(_ offset: Int, by delta: Int, replacing range: NSRange) -> Int {
    switch offset {
    case ..<range.location: offset
    case range.location..<range.upperBound: range.location
    default: offset + delta
    }
}

extension String { func hasSameBytes(as other: String) -> Bool { isTriviallyIdentical(to: other) || utf8.elementsEqual(other.utf8) } }
