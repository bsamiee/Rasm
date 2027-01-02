internal import Algorithms
internal import AppKit
public import CoreGraphics
public import Foundation
internal import MemberwiseInit
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

@Observable @MainActor public final class EditorDocument: Identifiable {
    @MainActor private final class UndoStep {
        weak var session: EditorSession?
        let position: EditorSession.Position?
        let actionName: String?
        private(set) var edit: EditorSourceEdit

        init(session: EditorSession?, actionName: String?, edit: EditorSourceEdit) {
            self.session = session
            position = session?.position
            self.actionName = actionName
            self.edit = edit
        }

        func extended(by inverse: EditorSourceEdit, in session: EditorSession?) -> UndoStep? {
            (self.session === session ? inverse.joined(to: edit) : nil).map { joined in
                edit = joined
                return self
            }
        }
    }

    public nonisolated let id = UUID()
    public private(set) var text: String
    public let undoManager = UndoManager()
    public private(set) var lineage: UInt64 = 0
    public private(set) var revision = 0

    private(set) var problems = CodeDiagnosticIndex()

    @ObservationIgnored private(set) var lineIndex: CodeLineIndex
    @ObservationIgnored private(set) var lastDelta: (from: EditorDocumentVersion, edit: EditorSourceEdit)?
    @ObservationIgnored private weak var typing: UndoStep?
    @ObservationIgnored private let sessions = NSHashTable<EditorSession>.weakObjects()

    public init(_ text: String = "") {
        self.text = text
        lineIndex = CodeLineIndex(text: text)
        undoManager.groupsByEvent = false
    }

    public var version: EditorDocumentVersion { EditorDocumentVersion(documentID: id, lineage: lineage, revision: revision) }

    public var diagnostics: [CodeDiagnostic] {
        get { problems.ordered }
        set { problems = CodeDiagnosticIndex(newValue, in: lineIndex) }
    }

    var hasActiveInput: Bool { sessions.allObjects.contains(where: \.hasActiveInput) }

    @discardableResult public func replace(with next: String) -> Bool {
        switch next {
        case _ where next.hasSameBytes(as: text): return false
        default:
            undoManager.removeAllActions()
            (typing, lastDelta, problems) = (nil, nil, CodeDiagnosticIndex())
            text = next
            lineage &+= 1
            revision += 1
            lineIndex = CodeLineIndex(text: next)
            sessions.allObjects.forEach { session in session.restart() }
            return true
        }
    }

    func attach(_ session: EditorSession) { sessions.add(session) }
    func endTyping() { typing = nil }

    func change(_ edit: EditorSourceEdit) -> EditorChange {
        let next = edit.applying(to: text)
        return EditorChange(edit: edit, text: next, lines: lineIndex.applying(edit, to: next as NSString))
    }

    @discardableResult func commit(
        _ change: EditorChange, at expected: EditorDocumentVersion, selecting position: EditorSession.Position, in session: EditorSession, actionName: String? = nil, isTyping: Bool = false
    ) -> Bool {
        switch version {
        case expected where change.edit.isEmpty: session.move(to: position)
        case expected: apply(change, selecting: position, in: session, actionName: actionName, isTyping: isTyping)
        default: return false
        }
        return true
    }

    private func apply(_ change: EditorChange, selecting position: EditorSession.Position?, in session: EditorSession?, actionName: String?, isTyping: Bool = false) {
        record(change.edit.inverted(in: text), of: change.edit, in: session, actionName: actionName, isTyping: isTyping)
        lastDelta = (version, change.edit)
        (text, lineIndex) = (change.text, change.lines)
        revision += 1
        problems = problems.translated(by: change.edit, in: lineIndex)
        sessions.allObjects.forEach { pane in
            let stated = pane === session ? position : nil
            pane.scrollPosition = pane.scrollPosition?.translated(by: change.edit)
            pane.position = stated ?? pane.position.translated(by: change)
        }
    }

    private func record(_ inverse: EditorSourceEdit, of edit: EditorSourceEdit, in session: EditorSession?, actionName: String?, isTyping: Bool) {
        let isKey = actionName == nil && undoManager.groupingLevel == 0 && !undoManager.isUndoing && !undoManager.isRedoing && (isTyping || edit.isOneCharacter(over: inverse))
        let run = isKey ? typing?.extended(by: inverse, in: session) : nil
        let step = run ?? register(UndoStep(session: session, actionName: isKey ? String(localized: LocalizedStringResource.typing) : actionName, edit: inverse))
        typing = isKey && !edit.breaksLine && !inverse.breaksLine ? step : nil
    }

    private func register(_ step: UndoStep) -> UndoStep {
        let grouping = undoManager.groupingLevel == 0 ? (begin: undoManager.beginUndoGrouping, end: undoManager.endUndoGrouping) : nil
        grouping?.begin()
        defer { grouping?.end() }
        undoManager.registerUndo(withTarget: self) { document in document.apply(document.change(step.edit), selecting: step.position, in: step.session, actionName: step.actionName) }
        switch step.actionName {
        case let name?: undoManager.setActionName(name)
        case nil: return step
        }
        return step
    }
}

@Observable @MainActor public final class EditorSession {
    public enum ScrollTarget: Equatable, Sendable {
        case top
        case bottom
        case leading
        case trailing
        case selection
        case point(CGPoint)
        case rect(CGRect)
    }

    struct ScrollRequest: Identifiable {
        let id = UUID()
        let target: ScrollTarget
        let motion: Motion.Timing
    }

    struct Selection: Hashable {
        var ranges = [NSRange(location: 0, length: 0)]
        var affinity = NSTextSelection.Affinity.downstream
        var granularity = NSTextSelection.Granularity.character
        var isLogical = false
        var anchorPositionOffset: CGFloat = 0
        var secondary: Int?

        var start: Int { ranges.first?.location ?? 0 }

        func composed(in text: NSString) -> Self? {
            let placed = ranges.filter { range in range.location != NSNotFound }.map { range in
                let start = min(max(0, range.location), text.length)
                let characters = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: min(max(0, range.length), text.length - start)))
                return range.length > 0 && start < text.length ? characters : NSRange(location: characters.location, length: 0)
            }
            var next = covering(placed)
            next.secondary = secondary.map { offset in
                let caret = NSRange(location: min(max(0, offset), text.length), length: 0)
                return text.rangeOfComposedCharacterSequences(for: caret).location
            }
            return placed.isEmpty ? nil : next
        }

        fileprivate func overlaps(_ next: Self) -> Bool {
            ranges.contains { range in next.ranges.contains { other in range.location == other.location || range.location < other.upperBound && other.location < range.upperBound } }
        }

        func shifted(by offset: Int) -> Self {
            var next = self
            next.ranges = ranges.map { range in range.shifted(by: offset) }
            next.secondary = secondary.map { place in place + offset }
            return next
        }

        func translated(by edit: EditorSourceEdit, start: EditorSourceEdit.InsertionAffinity) -> Self {
            var next = self
            next.ranges = ranges.map { range in edit.translate(range, start: range.length > 0 ? start : .after) }
            next.secondary = secondary.map { offset in edit.offset(offset) }
            return next
        }

        fileprivate func covering(_ placed: [NSRange]) -> Self {
            let covered = placed.count > 1 ? RangeSet(placed.map { range in range.lowerBound..<range.upperBound }).ranges.map(NSRange.init) : placed
            var next = self
            next.ranges = covered.isEmpty ? Array(placed.prefix(1)) : covered
            return next
        }
    }

    struct Position: Equatable {
        var selections = [Selection()]
        var folds = Set<Range<Int>>()

        var ranges: [NSRange] { selections.flatMap(\.ranges).sorted { left, right in left.location < right.location } }
        var revealed: Self {
            let selected = ranges
            let hidden = folds.filter { fold in !selected.contains { range in fold.contains(range.location) || range.lowerBound < fold.lowerBound && range.upperBound > fold.lowerBound } }
            return Self(selections: selections, folds: hidden)
        }

        func selecting(_ given: [Selection], in text: String) -> Self {
            let source = text as NSString
            let ordered = given.compactMap { selection in selection.composed(in: source) }.sorted { left, right in left.start < right.start }
            let interleaved = ordered.contains { selection in selection.ranges.count > 1 }
            let distinct =
                ordered.count < 2
                ? ordered
                : ordered.reduce(into: [Selection]()) { kept, next in
                    let shared = kept.suffix(interleaved ? kept.count : 1).indices(where: next.overlaps)
                    let index = shared.ranges.first?.lowerBound ?? kept.endIndex
                    let merged = kept[shared].first.map { first in first.covering(kept[shared].flatMap(\.ranges) + next.ranges) }
                    kept.removeSubranges(shared)
                    kept.insert(merged ?? next, at: index)
                }
            return Self(selections: distinct.isEmpty ? Self().selections : distinct, folds: folds)
        }

        func translated(by change: EditorChange, selectionStart: EditorSourceEdit.InsertionAffinity = .after) -> Self {
            let moved = selections.map { selection in selection.translated(by: change.edit, start: selectionStart) }
            return Self(folds: change.lines.completeLineFolds(change.edit.translate(folds))).selecting(moved, in: change.text)
        }
    }

    struct Presentation: Equatable {
        let version: EditorDocumentVersion
        let position: Position
        let problems: CodeDiagnosticIndex
        let scroll: ScrollRequest.ID?
    }

    enum ScrollPosition: Equatable {
        case top
        case fragment(offset: Int, distance: CGFloat, x: CGFloat)

        func translated(by edit: EditorSourceEdit) -> Self {
            switch self {
            case .top: .top
            case .fragment(let offset, let distance, let x): .fragment(offset: edit.offset(offset), distance: distance, x: x)
            }
        }
    }

    public let document: EditorDocument
    var position = Position()
    var hasActiveInput = false

    private var request: ScrollRequest?

    @ObservationIgnored private var answered: ScrollRequest.ID?
    @ObservationIgnored var scrollPosition: ScrollPosition?

    public init(document: EditorDocument) {
        self.document = document
        document.attach(self)
    }

    public var selectedRanges: [NSRange] { position.ranges }
    var folds: Set<Range<Int>> { position.folds }
    var presentation: Presentation { Presentation(version: document.version, position: position, problems: document.problems, scroll: request?.id) }

    // --- [SELECTION]

    public func select(_ ranges: [NSRange]) {
        let held = Dictionary(position.selections.map { selection in (selection.ranges, selection) }) { first, _ in first }
        let selections = ranges == selectedRanges ? position.selections : ranges.map { range in held[[range]] ?? Selection(ranges: [range]) }
        move(to: position.selecting(selections, in: document.text))
    }

    public func scroll(to target: ScrollTarget, motion: Motion.Timing = .instant) {
        position = target == .selection ? position.revealed : position
        request = ScrollRequest(target: target, motion: motion)
    }

    @discardableResult func move(to next: Position) -> Bool {
        switch next {
        case position: return false
        default:
            document.endTyping()
            position = next
            return true
        }
    }

    func takeScroll() -> ScrollRequest? { exchange(&answered, with: request?.id) == request?.id ? nil : request }
    func unfold(_ range: Range<Int>) { position.folds.remove(range) }

    fileprivate func restart() {
        position = Position().selecting(position.selections, in: document.text)
        (scrollPosition, request) = (nil, nil)
    }

    // --- [EDITING]

    @discardableResult public func perform(_ command: CodeEditingCommand, indentation: Indentation = .automatic, tabWidth: Int = 4) -> Bool {
        switch command {
        case _ where document.hasActiveInput: return false
        case .moveLinesUp: moveLines(down: false)
        case .moveLinesDown: moveLines(down: true)
        case .indentLines:
            let unit = indentation.unit(in: document.text)
            replaceIndentation(named: .indentLines) { _ in (0, unit) }
        case .outdentLines:
            let unit = indentation.unit(in: document.text)
            let width = unit == "\t" ? max(1, tabWidth) : unit.count
            replaceIndentation(named: .outdentLines) { line in (line.first == "\t" ? 1 : line.prefix(width).prefix { character in character == " " }.count, "") }
        case .toggleFold: toggleFolds()
        case .unfoldAll: position.folds = []
        case .nextProblem, .previousProblem: return selectProblem(forward: command == .nextProblem)
        }
        return true
    }

    @discardableResult func replace(
        _ edit: EditorSourceEdit, at version: EditorDocumentVersion, selecting ranges: [NSRange]? = nil, selectionStart: EditorSourceEdit.InsertionAffinity = .after, actionName: String
    ) -> String? {
        let change = document.version == version && !document.hasActiveInput && !edit.isEmpty ? document.change(edit) : nil
        return change.flatMap { change in
            let moved = position.translated(by: change, selectionStart: selectionStart)
            let stated = ranges.map { ranges in moved.selecting(ranges.map { range in Selection(ranges: [range]) }, in: change.text) }
            return document.commit(change, at: version, selecting: stated ?? moved, in: self, actionName: actionName) ? change.text : nil
        }
    }

    private func moveLines(down: Bool) {
        let (change, moved) = document.lineIndex.moving(position, down: down, in: document.text)
        document.commit(change, at: document.version, selecting: moved, in: self, actionName: String(localized: LocalizedStringResource.moveLines))
        scroll(to: .selection)
    }

    private func replaceIndentation(named name: LocalizedStringResource, _ change: (_ line: String) -> (removed: Int, text: String)) {
        let (source, lines) = (document.text as NSString, document.lineIndex)
        let replacements = lines.covering(selectedRanges).ranges.joined().map { line -> EditorSourceEdit.Replacement in
            let range = lines.lineRange(forLine: line)
            let (removed, text) = change(source.substring(with: range))
            return .init(range: NSRange(location: range.location, length: removed), text: text)
        }
        replace(EditorSourceEdit(replacements.filter { change in change.range.length > 0 || !change.text.isEmpty }), at: document.version, actionName: String(localized: name))
    }

    private func toggleFolds() {
        let lines = document.lineIndex
        let selected = lines.covering(selectedRanges).ranges.compactMap { block -> Range<Int>? in
            let end = lines.lineRange(forLine: block.upperBound - 1).upperBound
            let body = lines.lineRange(forLine: block.lowerBound).upperBound..<end
            return block.count == 1 ? folds.longest(from: end) : body.isEmpty ? nil : body
        }
        let next = folds.symmetricDifference(selected)
        let shown = position.selections.map { selection in
            next.lazy.filter { fold in fold.contains(selection.start) }.map(\.lowerBound).min().map { start in Selection(ranges: [NSRange(location: max(0, start - 1), length: 0)]) } ?? selection
        }
        move(to: Position(folds: next).selecting(shown, in: document.text))
    }

    private func selectProblem(forward: Bool) -> Bool {
        let (problems, caret) = (document.diagnostics, position.selections.first?.start ?? 0)
        let index = problems.partitioningIndex { problem in forward ? problem.range.location > caret : problem.range.location >= caret }
        let next = forward ? problems[index...].first ?? problems.first : problems[..<index].last ?? problems.last
        switch next {
        case let problem?:
            select([problem.range])
            scroll(to: .selection)
            return true
        case nil: return false
        }
    }
}

@MemberwiseInit(.public) public struct EditorDocumentVersion: Hashable, Sendable {
    public let documentID: UUID
    public let lineage: UInt64
    public let revision: Int

    public func isSameLineage(as other: Self) -> Bool { documentID == other.documentID && lineage == other.lineage }
}

public enum CodeEditingCommand: Hashable, Sendable {
    case moveLinesUp
    case moveLinesDown
    case indentLines
    case outdentLines
    case toggleFold
    case unfoldAll
    case nextProblem
    case previousProblem

    var editsText: Bool {
        switch self {
        case .moveLinesUp, .moveLinesDown, .indentLines, .outdentLines: true
        case .toggleFold, .unfoldAll, .nextProblem, .previousProblem: false
        }
    }
}

public enum Indentation: Hashable, Sendable {
    case automatic
    case tabs
    case spaces(Int)

    func unit(in text: String) -> String {
        switch self {
        case .tabs: "\t"
        case .spaces(let count): String(repeating: " ", count: max(1, count))
        case .automatic: text.firstMatch(of: /^(?:\t| {2,8})(?=\S)/.anchorsMatchLineEndings()).map { match in String(match.output) } ?? "\t"
        }
    }

    private static let openings: Set<Character> = ["{", "[", "("]

    func newline(after line: String, in text: String) -> String {
        let deepens = line.last { !$0.isWhitespace }.map(Self.openings.contains) == true
        return "\n" + line.prefix { character in character == " " || character == "\t" } + (deepens ? unit(in: text) : "")
    }
}

struct EditorChange {
    let edit: EditorSourceEdit
    let text: String
    let lines: CodeLineIndex
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<Range<Int>> { func longest(from start: Int) -> Element? { filter { fold in fold.lowerBound == start }.max { left, right in left.upperBound < right.upperBound } } }
