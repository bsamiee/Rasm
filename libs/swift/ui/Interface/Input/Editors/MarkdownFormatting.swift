internal import Algorithms
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownFormat {
    let mark: String
    let intent: InlinePresentationIntent

    func contents(in runs: [(range: NSRange, intent: InlinePresentationIntent)], of source: NSString) -> [NSRange] {
        runs.filter { run in run.intent.contains(intent) }.chunked { left, right in
            left.range.upperBound <= right.range.location && source.substring(with: NSRange(left.range.upperBound..<right.range.location)).allSatisfy("*_~`".contains)
        }.compactMap { group in group.first.map { first in NSRange(first.range.location..<(group.last ?? first).range.upperBound) } }
    }

    func toggling(_ selections: [NSRange], contents: [NSRange], in source: NSString) -> (edit: EditorSourceEdit, selections: [NSRange]) {
        let distinct = selections.uniqued { selection in selection.length > 0 ? selection : source.wordRange(around: selection.location) }
        let pieces = distinct.map { selection in lines(of: selection, in: source) }
        let targets = merging(pieces.flatMap(\.self), contents: contents, in: source)
        let isOn = isActive(over: selections, contents: contents, in: source)
        let changes = targets.map { target in isOn ? removal(around: target, contents: contents, in: source) : addition(to: target, contents: contents, in: source) }
        let shifts = changes.map(\.delta).reductions(0) { shift, delta in shift + delta }
        let moved = zip(changes, shifts).map { change, shift in NSRange(location: change.selection.location + shift, length: change.selection.length) }
        let kept = pieces.compactMap { lines -> NSRange? in
            let held = zip(targets, moved).filter { target, _ in lines.contains { line in Self.holds(target, line) } }.map(\.1)
            return held.first.map { first in held.reduce(first) { whole, range in NSUnionRange(whole, range) } }
        }
        return (EditorSourceEdit(changes.flatMap(\.replacements)), kept)
    }

    func isActive(over selections: [NSRange], contents: [NSRange], in source: NSString) -> Bool {
        let pieces = selections.flatMap { selection in lines(of: selection, in: source) }
        return !pieces.isEmpty && pieces.allSatisfy { piece in enclosing(piece, contents: contents) != nil }
    }

    // --- [CHANGES]

    private static func holds(_ range: NSRange, _ piece: NSRange) -> Bool { range.location <= piece.location && range.upperBound >= piece.upperBound }

    private func enclosing(_ piece: NSRange, contents: [NSRange]) -> NSRange? { contents.first { content in Self.holds(content, piece) } }

    private func merging(_ pieces: [NSRange], contents: [NSRange], in source: NSString) -> [NSRange] {
        let reaching = pieces.map { piece in
            let word = piece.length > 0 ? piece : source.wordRange(around: piece.location)
            let shared = contents.filter { content in NSIntersectionRange(content, word).length > 0 || Self.holds(content, piece) }
            return (piece: piece, reach: shared.reduce(piece) { whole, content in NSUnionRange(whole, content) })
        }
        return reaching.chunked { left, right in left.reach.upperBound > right.reach.location }.compactMap { group in
            group.first.flatMap { first in group.last.map { last in NSUnionRange(first.piece, last.piece) } }
        }
    }

    private func removal(around piece: NSRange, contents: [NSRange], in source: NSString) -> (replacements: [EditorSourceEdit.Replacement], selection: NSRange, delta: Int) {
        let held = enclosing(piece, contents: contents).flatMap { content in marks(around: content, in: source) }
        let removed = held.map { marks in [marks.opening, marks.closing] } ?? []
        return (
            removed.map { range in .init(range: range, text: "") }, NSRange(location: piece.location - (removed.first?.length ?? 0), length: piece.length),
            -removed.reduce(0) { sum, range in sum + range.length }
        )
    }

    private func addition(to piece: NSRange, contents: [NSRange], in source: NSString) -> (replacements: [EditorSourceEdit.Replacement], selection: NSRange, delta: Int) {
        let count = mark.utf16.count
        let word = piece.length > 0 ? piece : source.wordRange(around: piece.location)
        let inner = contents.filter { content in NSIntersectionRange(content, word).length > 0 }.compactMap { content in marks(around: content, in: source) }
        let whole = inner.reduce(source.trimming(word)) { whole, marks in NSUnionRange(whole, NSUnionRange(marks.opening, marks.closing)) }
        let removed = inner.flatMap { marks in [marks.opening, marks.closing] }
        let length = whole.length - removed.reduce(0) { sum, range in sum + range.length }
        let replacements =
            [EditorSourceEdit.Replacement(range: NSRange(location: whole.location, length: 0), text: mark)] + removed.map { range in .init(range: range, text: "") } + [
                .init(range: NSRange(location: whole.upperBound, length: 0), text: mark)
            ]
        let selection = piece.length > 0 ? NSRange(location: whole.location + count, length: length) : NSRange(location: piece.location + count, length: 0)
        return (replacements, selection, 2 * count + length - whole.length)
    }

    private func marks(around content: NSRange, in source: NSString) -> (opening: NSRange, closing: NSRange)? {
        let text = CharacterSet(charactersIn: "*_~`").inverted
        let before = source.rangeOfCharacter(from: text, options: .backwards, range: NSRange(0..<content.location))
        let after = source.rangeOfCharacter(from: text, range: NSRange(content.upperBound..<source.length))
        let head = NSRange((before.location == NSNotFound ? 0 : before.upperBound)..<content.location)
        let tail = NSRange(content.upperBound..<(after.location == NSNotFound ? source.length : after.location))
        return [mark, mark.replacing("*", with: "_")].firstNonNil { mark in
            let (opening, closing) = (source.range(of: mark, options: .backwards, range: head), source.range(of: mark, range: tail))
            return opening.location == NSNotFound || closing.location == NSNotFound ? nil : (opening, closing)
        }
    }

    private func lines(of selection: NSRange, in source: NSString) -> [NSRange] {
        let text = source.substring(with: selection)
        let opensLine = source.lineRange(for: NSRange(location: selection.location, length: 0)).location == selection.location
        let pieces = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated().compactMap { index, line -> NSRange? in
            let signs = line.prefix { character in character == "#" }.count
            let heading = signs > 0 && line.dropFirst(signs).first == " " ? signs + 1 : 0
            let opening = index > 0 || opensLine ? MarkdownLineOpening(line)?.length ?? heading : 0
            let range = NSRange(line.startIndex..<line.endIndex, in: text)
            return opening < range.length ? NSRange(location: selection.location + range.location + opening, length: range.length - opening) : nil
        }
        return pieces.isEmpty ? [selection] : pieces
    }
}

@MainActor final class MarkdownFormatting {
    private var scanned: (version: EditorDocumentVersion, blocks: [(offset: Int, block: MarkdownBlock)])?
    private var parsed: [MarkdownBlock: [(range: NSRange, intent: InlinePresentationIntent)]] = [:]

    func active(_ commands: [RichTextCommand], in session: EditorSession, configuration: MarkdownEditingConfiguration) -> Set<RichTextCommand> {
        let (source, runs) = (session.document.text as NSString, runs(in: session, configuration: configuration))
        return Set(
            commands.filter { command in command.markdown.map { format in format.isActive(over: session.selectedRanges, contents: format.contents(in: runs, of: source), in: source) } ?? false })
    }

    func apply(_ command: RichTextCommand, to session: EditorSession, configuration: MarkdownEditingConfiguration) {
        let (text, version) = (session.document.text, session.document.version)
        let source = text as NSString
        let change = command.markdown.map { format in format.toggling(session.selectedRanges, contents: format.contents(in: runs(in: session, configuration: configuration), of: source), in: source) }
        switch change {
        case let change? where !change.edit.isEmpty && !session.document.hasActiveInput:
            let after = change.edit.applying(to: text)
            session.document.commit(
                after, edit: change.edit, selection: session.position.selecting(change.selections, in: after), in: session, at: version, actionName: String(localized: command.label))
        case .some, nil: ()
        }
    }

    private func runs(in session: EditorSession, configuration: MarkdownEditingConfiguration) -> [(range: NSRange, intent: InlinePresentationIntent)] {
        let selected = blocks(of: session.document).filter { entry in
            session.selectedRanges.contains { range in range.location <= entry.offset + entry.block.utf16Length && range.upperBound >= entry.offset }
        }
        let known = parsed
        parsed = Dictionary(
            selected.map { entry in
                (entry.block, known[entry.block] ?? configuration.parse(entry.block.source).sourceRuns(in: entry.block.source).map { run, range in (range, run.inlinePresentationIntent ?? []) })
            }, uniquingKeysWith: { first, _ in first })
        return selected.flatMap { entry in
            (parsed[entry.block] ?? []).filter { run in run.range.upperBound <= entry.block.utf16Length }.map { run in
                (NSRange(location: run.range.location + entry.offset, length: run.range.length), run.intent)
            }
        }
    }

    private func blocks(of document: EditorDocument) -> [(offset: Int, block: MarkdownBlock)] {
        switch scanned {
        case let held? where held.version == document.version: return held.blocks
        case .some, nil:
            let blocks = MarkdownBlock.blocks(of: document.text)
            let placed = zip(blocks.lazy.map(\.utf16Length).reductions(0, +), blocks).map { offset, block in (offset: offset, block: block) }
            scanned = (document.version, placed)
            return placed
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RichTextCommand {
    public static let markdown = allCases.filter { command in command.markdown != nil }

    fileprivate var markdown: MarkdownFormat? {
        switch self {
        case .bold: MarkdownFormat(mark: "**", intent: .stronglyEmphasized)
        case .italic: MarkdownFormat(mark: "*", intent: .emphasized)
        case .strikethrough: MarkdownFormat(mark: "~~", intent: .strikethrough)
        case .inlineCode: MarkdownFormat(mark: "`", intent: .code)
        case .underline, .clearFormatting: nil
        }
    }
}

extension NSString {
    fileprivate func wordRange(around location: Int) -> NSRange {
        let others = CharacterSet.alphanumerics.inverted
        let start = rangeOfCharacter(from: others, options: .backwards, range: NSRange(0..<location))
        let end = rangeOfCharacter(from: others, range: NSRange(location..<length))
        return NSRange((start.location == NSNotFound ? 0 : start.upperBound)..<(end.location == NSNotFound ? length : end.location))
    }

    fileprivate func trimming(_ range: NSRange) -> NSRange {
        let shown = CharacterSet.whitespacesAndNewlines.inverted
        let (first, last) = (rangeOfCharacter(from: shown, range: range), rangeOfCharacter(from: shown, options: .backwards, range: range))
        return first.location == NSNotFound ? NSRange(location: range.location, length: 0) : NSRange(first.location..<last.upperBound)
    }
}
