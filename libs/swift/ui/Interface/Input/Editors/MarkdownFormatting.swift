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
        let limits = reaching.map(\.reach.upperBound).reductions { limit, end in max(limit, end) }
        return Array(zip(reaching, limits)).chunked { left, right in left.1 > right.0.reach.location }.map { group in
            group.dropFirst().reduce(group[group.startIndex].0.piece) { whole, entry in NSUnionRange(whole, entry.0.piece) }
        }
    }

    private func removal(around piece: NSRange, contents: [NSRange], in source: NSString) -> (replacements: [EditorSourceEdit.Replacement], selection: NSRange, delta: Int) {
        let held = enclosing(piece, contents: contents).flatMap { content in marks(around: content, in: source) }
        let removed = held.map { marks in [marks.opening, marks.closing] } ?? []
        return (
            removed.map { range in .init(range: range, text: "") }, piece.shifted(by: -(removed.first?.length ?? 0)), -removed.reduce(0) { sum, range in sum + range.length }
        )
    }

    private func addition(to piece: NSRange, contents: [NSRange], in source: NSString) -> (replacements: [EditorSourceEdit.Replacement], selection: NSRange, delta: Int) {
        let word = piece.length > 0 ? piece : source.wordRange(around: piece.location)
        let inner = contents.filter { content in NSIntersectionRange(content, word).length > 0 }.compactMap { content in marks(around: content, in: source) }
        let whole = inner.reduce(source.trimming(word)) { whole, marks in NSUnionRange(whole, NSUnionRange(marks.opening, marks.closing)) }
        let removed = inner.flatMap { marks in [marks.opening, marks.closing] }
        let text = EditorSourceEdit(removed.map { range in .init(range: range.shifted(by: -whole.location), text: "") }).applying(to: source.substring(with: whole))
        let (opening, closing) = intent == .code ? text.markdownCodeMarks : (mark, mark)
        let replacements: [EditorSourceEdit.Replacement] =
            [EditorSourceEdit.Replacement(range: NSRange(location: whole.location, length: 0), text: opening)] + removed.map { range in .init(range: range, text: "") } + [
                .init(range: NSRange(location: whole.upperBound, length: 0), text: closing)
            ]
        let (start, length) = (opening.utf16.count, text.utf16.count)
        let selection = piece.length > 0 ? NSRange(location: whole.location + start, length: length) : piece.shifted(by: start)
        return (replacements, selection, start + length + closing.utf16.count - whole.length)
    }

    private func marks(around content: NSRange, in source: NSString) -> (opening: NSRange, closing: NSRange)? {
        let text = CharacterSet(charactersIn: "*_~`").inverted
        let before = source.rangeOfCharacter(from: text, options: .backwards, range: NSRange(0..<content.location))
        let after = source.rangeOfCharacter(from: text, range: NSRange(content.upperBound..<source.length))
        let head = NSRange((before.location == NSNotFound ? 0 : before.upperBound)..<content.location)
        let tail = NSRange(content.upperBound..<(after.location == NSNotFound ? source.length : after.location))
        let fence = String(source.substring(with: head).suffix { character in character == "`" })
        let inner = source.substring(with: content)
        let padding = intent == .code && inner.hasPrefix(" ") && inner.hasSuffix(" ") && !inner.allSatisfy(\.isWhitespace) ? 1 : 0
        return (intent == .code ? [fence] : [mark, mark.replacing("*", with: "_")]).firstNonNil { mark in
            let (opening, closing) = (source.range(of: mark, options: .backwards, range: head), source.range(of: mark, range: tail))
            return opening.location == NSNotFound || closing.location == NSNotFound
                ? nil : (NSRange(opening.location..<(opening.upperBound + padding)), NSRange((closing.location - padding)..<closing.upperBound))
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
    private var scanned: (version: EditorDocumentVersion, occurrences: [(offset: Int, block: MarkdownBlock)])?
    private var parsed: (configuration: CodeHighlighter.ID, blocks: [MarkdownBlock: [(range: NSRange, intent: InlinePresentationIntent)]])?

    func active(_ commands: [RichTextCommand], in session: EditorSession, configuration: MarkdownEditingConfiguration) -> Set<RichTextCommand> {
        let (source, runs) = (session.document.text as NSString, runs(in: session, configuration: configuration))
        return Set(
            commands.filter { command in command.markdown.map { format in format.isActive(over: session.selectedRanges, contents: format.contents(in: runs, of: source), in: source) } ?? false })
    }

    func apply(_ command: RichTextCommand, to session: EditorSession, configuration: MarkdownEditingConfiguration) {
        let source = session.document.text as NSString
        command.markdown.map { format in
            let change = format.toggling(session.selectedRanges, contents: format.contents(in: runs(in: session, configuration: configuration), of: source), in: source)
            session.replace(change.edit, at: session.document.version, selecting: change.selections, actionName: String(localized: command.label))
        }
    }

    private func runs(in session: EditorSession, configuration: MarkdownEditingConfiguration) -> [(range: NSRange, intent: InlinePresentationIntent)] {
        let occurrences = scanned.flatMap { scanned in scanned.version == session.document.version ? scanned.occurrences : nil } ?? MarkdownBlock.occurrences(in: session.document.text)
        scanned = (session.document.version, occurrences)
        let selected = occurrences.filter { offset, block in session.selectedRanges.contains { range in range.location <= offset + block.utf16Length && range.upperBound >= offset } }
        let known = parsed.flatMap { parsed in parsed.configuration == configuration.id ? parsed.blocks : nil } ?? [:]
        let blocks = Dictionary(selected.map(\.block).uniqued().map { block in (block, known[block] ?? Self.runs(of: block, configuration: configuration)) }, uniquingKeysWith: { first, _ in first })
        parsed = (configuration.id, blocks)
        return selected.flatMap { offset, block in (blocks[block] ?? []).map { run in (run.range.shifted(by: offset), run.intent) } }
    }

    private static func runs(of block: MarkdownBlock, configuration: MarkdownEditingConfiguration) -> [(range: NSRange, intent: InlinePresentationIntent)] {
        configuration.parse(block.source).sourceRuns(in: block.source).filter { run in run.isExact && run.range.upperBound <= block.utf16Length }.map { run in
            (run.range, run.run.inlinePresentationIntent ?? [])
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
