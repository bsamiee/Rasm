internal import Algorithms
internal import AppKit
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

struct EditorDocumentDelta {
    let from: EditorDocumentVersion
    let to: EditorDocumentVersion
    let edit: EditorSourceEdit
    let lineEdit: CodeLineEdit
    let transactionID: UUID?
    let attributedRanges: [NSRange]
}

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
            case (.source(let lhs), .source(let rhs)): lhs.utf16.count == rhs.utf16.count && lhs.utf16.elementsEqual(rhs.utf16)
            case (.attributed(let lhs), .attributed(let rhs)): lhs == rhs && String(lhs.characters).utf16.elementsEqual(String(rhs.characters).utf16)
            default: false
            }
        }
    }

    @MainActor private final class UndoStep {
        weak var session: EditorSession?
        let content: Content?
        var edit: EditorSourceEdit

        init(session: EditorSession?, content: Content?, edit: EditorSourceEdit) {
            self.session = session
            self.content = content
            self.edit = edit
        }
    }

    public nonisolated let id = UUID()
    public private(set) var content: Content
    public let undoManager = UndoManager()
    public private(set) var lineage: UInt64 = 0
    public private(set) var revision = 0

    @ObservationIgnored private(set) var lineIndex: CodeLineIndex
    @ObservationIgnored private(set) var lastDelta: EditorDocumentDelta?
    @ObservationIgnored private var typing: UndoStep?
    @ObservationIgnored private let sessions = NSHashTable<EditorSession>.weakObjects()

    public init(_ content: Content) {
        self.content = content
        lineIndex = CodeLineIndex(text: content.string)
        undoManager.groupsByEvent = false
    }

    public var version: EditorDocumentVersion { EditorDocumentVersion(documentID: id, lineage: lineage, revision: revision) }
    var hasActiveInput: Bool { sessions.allObjects.contains(where: \.hasActiveInput) }

    public func replace(with content: Content) {
        switch self.content {
        case content: break
        default:
            undoManager.removeAllActions()
            typing = nil
            self.content = content
            lineage &+= 1
            revision += 1
            lineIndex = CodeLineIndex(text: content.string)
            lastDelta = nil
            sessions.allObjects.forEach { session in session.resetAfterReplacement() }
        }
    }

    func attach(_ session: EditorSession) { sessions.add(session) }

    func endTyping() { typing = nil }

    func commit(
        _ content: Content, selection: EditorSession.Position, in session: EditorSession, at expectedVersion: EditorDocumentVersion, transactionID: UUID? = nil, actionName: String? = nil,
        edit: EditorSourceEdit? = nil, attributedRanges: [NSRange] = [], isTyping: Bool = false
    ) {
        switch (version == expectedVersion, edit, attributedRanges.isEmpty) {
        case (true, let explicit?, _) where !explicit.isEmpty && !self.content.isAttributed && !content.isAttributed:
            restore(content: content, position: selection, in: session, transactionID: transactionID, actionName: actionName, edit: explicit, attributedRanges: attributedRanges, isTyping: isTyping)
        case (true, _, false) where self.content.isAttributed && content.isAttributed:
            restore(content: content, position: selection, in: session, transactionID: transactionID, actionName: actionName, edit: edit ?? EditorSourceEdit([]), attributedRanges: attributedRanges)
        case (true, _, _) where self.content != content:
            restore(content: content, position: selection, in: session, transactionID: transactionID, actionName: actionName, edit: edit, attributedRanges: attributedRanges, isTyping: isTyping)
        case (true, _, _) where session.position != selection: session.position = selection
        default: break
        }
    }

    private func restore(
        content: Content, position: EditorSession.Position?, in session: EditorSession?, transactionID: UUID?, actionName: String?, edit proposedEdit: EditorSourceEdit?, attributedRanges: [NSRange],
        isTyping: Bool = false
    ) {
        let before = self.content.string
        let after = content.string
        let edit = proposedEdit ?? EditorSourceEdit(from: before, to: after)
        let reverse = edit.inverted(in: before)
        let isSource = !self.content.isAttributed && !content.isAttributed
        let isKey = actionName == nil && !undoManager.isUndoing && !undoManager.isRedoing && (isTyping || edit.isOneCharacter(over: reverse))
        let joined = isKey ? typing.flatMap { step in step.session === session ? reverse.joined(to: step.edit) : nil } : nil
        switch joined {
        case let joined?: typing?.edit = joined
        case nil:
            let step = UndoStep(session: session, content: isSource ? nil : self.content, edit: reverse)
            registerUndo(of: step, position: session?.position, attributedRanges: attributedRanges, actionName: isKey ? String(localized: "Typing", bundle: .module) : actionName)
            typing = isKey ? step : nil
        }
        typing = edit.breaksLine ? nil : typing
        let previousVersion = version
        self.content = content
        revision += 1
        let lineEdit = lineIndex.apply(edit, to: after as NSString)
        lastDelta = EditorDocumentDelta(from: previousVersion, to: version, edit: edit, lineEdit: lineEdit, transactionID: transactionID, attributedRanges: attributedRanges)
        let panes = sessions.allObjects
        let updatedIndex = lineIndex
        panes.forEach { pane in
            switch (pane === session, position) {
            case (true, let position?): pane.position = position
            default: pane.translate(edit, in: after, lineIndex: pane.folds.isEmpty ? nil : updatedIndex)
            }
        }
    }

    private func registerUndo(of step: UndoStep, position: EditorSession.Position?, attributedRanges: [NSRange], actionName: String?) {
        let register = { [undoManager] in
            undoManager.registerUndo(withTarget: self) { document in
                document.restore(
                    content: step.content ?? .source(step.edit.applying(to: document.content.string)), position: position, in: step.session, transactionID: nil, actionName: actionName,
                    edit: step.edit, attributedRanges: attributedRanges)
            }
            actionName.map(undoManager.setActionName)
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
        var typing: AttributeContainer?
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
            return Self(selections: selection, folds: folds, typing: selection == selections ? typing : nil, affinity: affinity ?? self.affinity)
        }

        func translating(_ edit: EditorSourceEdit, in text: String, lineIndex: CodeLineIndex?, selectionStart: EditorSourceEdit.InsertionAffinity = .after) -> Self {
            let ranges = selections.map { edit.translate($0, start: $0.length > 0 ? selectionStart : .after) }
            let nextFolds = lineIndex.map { $0.completeLineFolds(edit.translate(folds)) } ?? []
            return Self(selections: selections, folds: nextFolds, typing: typing, affinity: affinity).selecting(ranges, in: text)
        }
    }

    struct Presentation: Equatable {
        let version: EditorDocumentVersion
        let position: Position
    }

    public let document: EditorDocument
    var position = Position()
    var hasActiveInput = false

    @ObservationIgnored var scrollOrigin = CGPoint.zero

    public init(document: EditorDocument) {
        self.document = document
        document.attach(self)
    }

    public var selectedRanges: [NSRange] { position.selections }
    var folds: Set<Range<Int>> { position.folds }
    var presentation: Presentation { Presentation(version: document.version, position: position) }

    public func select(_ ranges: [NSRange]) { position = position.selecting(ranges, in: document.content.string) }

    fileprivate func resetAfterReplacement() { position = Position(selections: selectedRanges, affinity: position.affinity).selecting(selectedRanges, in: document.content.string) }

    fileprivate func translate(_ edit: EditorSourceEdit, in source: String, lineIndex: CodeLineIndex?) { position = position.translating(edit, in: source, lineIndex: lineIndex) }

    func unfold(_ range: Range<Int>) { position.folds = folds.subtracting([range]) }

    func replace(_ edit: EditorSourceEdit, at version: EditorDocumentVersion, selectionStart: EditorSourceEdit.InsertionAffinity, actionName: String) -> EditorDocument.Content? {
        switch document.version {
        case version where !document.hasActiveInput:
            let content = edit.applying(to: document.content)
            let text = content.string
            let updatedIndex: CodeLineIndex? =
                folds.isEmpty
                ? nil
                : {
                    var next = document.lineIndex
                    next.apply(edit, to: text as NSString)
                    return next
                }()
            let selection = position.translating(edit, in: text, lineIndex: updatedIndex, selectionStart: selectionStart)
            document.commit(content, selection: selection, in: self, at: version, actionName: actionName, edit: edit)
            return content
        default: return nil
        }
    }

    public func perform(_ command: CodeEditingCommand, indentation: Indentation = .automatic, tabWidth: Int = 4) {
        switch (document.hasActiveInput, document.content) {
        case (true, _), (_, .attributed): break
        case (false, .source(let text)):
            let lines = document.lineIndex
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
                            let start = lines.lineStart(forLine: block.lowerBound + 1)
                            let end = lines.lineRange(forLine: block.upperBound - 1).upperBound
                            return start < end ? start..<end : nil
                        }
                    })
                let nextFolds = folds.symmetricDifference(selected)
                let selections = selectedRanges.map { range in
                    nextFolds.lazy.filter { $0.contains(range.location) }.map(\.lowerBound).min().map { start in NSRange(location: max(0, start - 1), length: 0) } ?? range
                }
                position = Position(selections: selectedRanges, folds: nextFolds, typing: position.typing, affinity: position.affinity).selecting(selections, in: text)
            case .moveLinesUp, .moveLinesDown:
                let changed = lines.moving(lines.covering(selectedRanges), down: command == .moveLinesDown, in: text, selections: selectedRanges, folds: folds)
                document.commit(
                    .source(changed.text), selection: Position(selections: changed.selections, folds: changed.folds, affinity: position.affinity), in: self, at: document.version,
                    actionName: String(localized: "Move Lines", bundle: .module), edit: changed.edit)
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
                let actionName = command == .indentLines ? String(localized: "Indent Lines", bundle: .module) : String(localized: "Outdent Lines", bundle: .module)
                document.commit(.source(edit.applying(to: text)), selection: selection, in: self, at: document.version, actionName: actionName, edit: edit)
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

    func applying(to content: EditorDocument.Content) -> EditorDocument.Content {
        switch (changes.isEmpty, content) {
        case (true, _): return content
        case (false, .source(let text)): return .source(applying(to: text))
        case (false, .attributed(let text)):
            let copy = NSMutableAttributedString(attributedString: NSAttributedString(text))
            changes.reversed().forEach { change in copy.replaceCharacters(in: change.replacement.range, with: change.replacement.text) }
            return .attributed(AttributedString(copy))
        }
    }

    func inverted(in text: String) -> Self {
        let source = text as NSString
        return Self(changes.map { change in Replacement(range: change.inserted, text: source.substring(with: change.replacement.range)) })
    }

    @MainActor func applyingIncrementally(to storage: NSTextStorage, attributed: AttributedString?, attributedRanges: [NSRange]) -> Bool {
        let ranges = changes.isEmpty ? attributedRanges : changes.map(\.replacement.range)
        let valid = !ranges.isEmpty && ranges.allSatisfy { $0.location >= 0 && $0.upperBound <= storage.length }
        let richText = attributed.map { NSAttributedString($0) }
        switch (changes.first, richText) {
        case (.some, _) where valid && richText.map({ text in changes.allSatisfy { $0.inserted.location >= 0 && $0.inserted.upperBound <= text.length } }) != false:
            changes.reversed().forEach { change in
                switch richText {
                case let text?: storage.replaceCharacters(in: change.replacement.range, with: text.attributedSubstring(from: change.inserted))
                case nil: storage.replaceCharacters(in: change.replacement.range, with: change.replacement.text)
                }
            }
            return true
        case (nil, let text?) where valid && ranges.allSatisfy({ $0.upperBound <= text.length }):
            ranges.forEach { range in unsafe text.enumerateAttributes(in: range) { attributes, subrange, _ in storage.setAttributes(attributes, range: subrange) } }
            return true
        default: return false
        }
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
