internal import AppKit
private import CasePathsCore
internal import Color
internal import ColorUI
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorRendering: NSObject, NSTextContentStorageDelegate {
    let content = NSTextContentStorage()
    let layout = NSTextLayoutManager()
    let highlighting = EditorHighlighting()
    weak var textView: EditorTextView?
    private(set) var contents = EditorContents()
    private(set) var look: EditorHost.Look?
    private(set) var find: FindQuery.Presentation?
    private(set) var style = EditorHost.Style()
    private var ink = RangeSet<Int>()
    private var revealed = RangeSet<Int>()

    init(container: NSTextContainer) {
        content.addTextLayoutManager(layout)
        layout.textContainer = container
        super.init()
        content.delegate = self
        layout.renderingAttributesValidator = { [weak self] _, fragment in MainActor.assumeIsolated { self?.validate(fragment) } }
        highlighting.onChange = { [weak self] in self?.repaint() }
    }

    var storage: NSTextStorage? { textView?.textLayoutManager == nil ? unsafe textView?.textStorage : content.textStorage }
    private var holdsInput: Bool { textView?.holdsInput == true }
    private var everything: RangeSet<Int> { RangeSet(0..<contents.lines.utf16Length) }

    private func offsets(of range: NSTextRange) -> Range<Int>? {
        let (lower, upper) = (layout.offset(of: range.location), layout.offset(of: range.endLocation))
        return lower >= 0 && upper > lower && upper <= contents.lines.utf16Length ? lower..<upper : nil
    }

    // --- [CONTENTS]

    func display(_ host: EditorHost, from previous: EditorDocumentVersion?) -> EditorHost.Look? {
        let (document, position, next) = (host.document, host.session.position, host.look)
        let found = host.found
        let restyled = look == next ? nil : next
        let isRelaid = restyled != nil || contents.folds != position.folds
        let isRecolored = isRelaid || find != found || contents.problems != document.problems
        let changed = previous == document.version ? RangeSet() : install(document, from: previous)
        contents = EditorContents(lines: document.lineIndex, folds: position.folds, problems: document.problems)
        (style, look, find) = (restyled?.style ?? style, next, found)
        highlighting.stylesSpans = !next.appearance.traits.isEmpty
        highlighting.update(for: document, mode: next.mode, isParked: host.isSuspended, behavior: host.behavior)
        ink.formUnion(isRecolored ? everything : changed)
        relayout(isRelaid ? everything : RangeSet())
        repaint()
        return restyled
    }

    func follow(_ edit: EditorSourceEdit, in text: NSString) {
        let lines = contents.lines.applying(edit, to: text)
        ink.formUnion(shift(by: edit, to: lines))
        contents = EditorContents(lines: lines, folds: lines.completeLineFolds(edit.translate(contents.folds)), problems: contents.problems)
    }

    func reveal(_ ranges: [NSRange]) {
        let selected = look?.mode.markdown?.marks == .hidden ? contents.lines.covering(ranges) : RangeSet()
        let changed = exchange(&revealed, with: selected).symmetricDifference(selected)
        relayout(lines: changed)
    }

    private func install(_ document: EditorDocument, from previous: EditorDocumentVersion?) -> RangeSet<Int> {
        let edit = document.lastDelta.flatMap { delta in delta.from == previous ? delta.edit : nil }
        var applied: EditorSourceEdit?
        let change: () -> Void = { [storage] in
            switch (edit, storage) {
            case (let edit?, let storage?) where edit.apply(to: storage) && storage.string.hasSameBytes(as: document.text): applied = edit
            case (_, let storage): storage?.setAttributedString(NSAttributedString(string: document.text))
            }
        }
        textView?.textLayoutManager == nil ? change() : content.performEditingTransaction(change)
        return shift(by: applied, to: document.lineIndex)
    }

    private func shift(by edit: EditorSourceEdit?, to lines: CodeLineIndex) -> RangeSet<Int> {
        highlighting.follow(edit, documentLength: lines.utf16Length)
        ink = edit?.translate(ink) ?? RangeSet()
        return edit?.changedLines(from: contents.lines, to: lines) ?? RangeSet(0..<lines.utf16Length)
    }

    // --- [PARAGRAPHS]

    func textContentManager(_: NSTextContentManager, shouldEnumerate element: NSTextElement, options _: NSTextContentManager.EnumerationOptions) -> Bool {
        let range = element.elementRange.flatMap(offsets)
        return range.map { range in !contents.folds.contains { fold in fold.lowerBound <= range.lowerBound && fold.upperBound >= range.upperBound } } ?? true
    }

    func textContentStorage(_: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        look.flatMap { look in
            content.textStorage.flatMap { storage in
                range.upperBound <= storage.length
                    ? NSTextParagraph(attributedString: styled(NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range)), at: range, in: look)) : nil
            }
        }
    }

    private func styled(_ line: NSMutableAttributedString, at range: NSRange, in look: EditorHost.Look) -> NSAttributedString {
        let (palette, context, runs) = (look.appearance.resolved, look.fontContext, highlighting.markdownRuns.overlapping(range, at: \.range))
        line.addAttributes(style.attributes, range: NSRange(location: 0, length: line.length))
        runs.forEach { run in
            let font = run.level.map { level in look.typography.font(for: look.metrics.heading(level)) } ?? style.font
            let attributes: [NSAttributedString.Key: Any?] = [
                .font: font.formatted(run.intent).resolve(in: context).ctFont as NSFont, .strikethroughStyle: run.intent.contains(.strikethrough) ? NSUnderlineStyle.single.rawValue : nil,
                .link: run.target?.url, .foregroundColor: run.role.map { role in palette[role].nsColor }
            ]
            line.addAttributes(attributes.compactMapValues { value in value }, range: NSIntersectionRange(range, run.range).shifted(by: -range.location))
        }
        let isRevealed = revealed.contains(contents.lines.lineIndex(atUTF16Offset: range.location))
        look.mode.markdown?.marks.apply(to: line, at: range, runs: runs, isRevealed: isRevealed, dimmed: palette[.punctuation].nsColor)
        look.appearance.traits.apply(to: line, at: range, spans: highlighting.spans, font: style.font, in: context)
        return line
    }

    private func relayout(_ ranges: RangeSet<Int>) { relayout(lines: contents.lines.covering(ranges.ranges.map(NSRange.init))) }

    private func relayout(lines: RangeSet<Int>) {
        lines.intersection(RangeSet(0..<contents.lines.lineCount)).ranges.compactMap { block in
            layout.textRange(contents.lines.lineStart(forLine: block.lowerBound)..<contents.lines.lineRange(forLine: block.upperBound - 1).upperBound)
        }.forEach(layout.invalidateLayout)
    }

    // --- [INK]

    func refresh(_ range: NSTextRange?) {
        let due: RangeSet<Int> = holdsInput ? RangeSet() : range.flatMap(offsets).map { visible in ink.intersection(RangeSet(visible)) } ?? RangeSet()
        ink.subtract(due)
        due.ranges.compactMap(layout.textRange).forEach(layout.invalidateRenderingAttributes)
    }

    private func repaint() {
        let damage = holdsInput ? EditorHighlighting.Damage() : highlighting.takeDamage()
        ink.formUnion(damage.ink)
        relayout(damage.layout)
        let visible = ink.isEmpty || holdsInput ? nil : layout.textViewportLayoutController.viewportRange
        refresh(visible)
        textView?.needsDisplay = visible != nil || textView?.needsDisplay == true
    }

    private func validate(_ fragment: NSTextLayoutFragment) {
        switch offsets(of: fragment.rangeInElement) {
        case nil: return
        case let visible? where holdsInput: ink.insert(contentsOf: visible)
        case let visible?:
            ink.remove(contentsOf: visible)
            layout.setRenderingAttributes([:], for: fragment.rangeInElement)
            paint(visible, in: look)
        }
    }

    private func paint(_ visible: Range<Int>, in current: EditorHost.Look?) {
        let (fragment, appearance) = (NSRange(visible), current?.appearance)
        switch (current, appearance) {
        case (let look?, let appearance?):
            func covered(_ range: NSRange) -> NSTextRange? {
                let shared = NSIntersectionRange(range, fragment)
                return shared.length > 0 ? layout.textRange(shared.lowerBound..<shared.upperBound) : nil
            }
            highlighting.spans.overlapping(fragment, at: \.range).compactMap { span in covered(span.range).map { ($0, appearance.resolved[span.role].nsColor) } }.forEach { range, color in
                layout.addRenderingAttribute(.foregroundColor, value: color, for: range)
            }
            contents.problems.overlapping(visible).compactMap { problem in covered(problem.range).map { ($0, appearance.resolved[problem.severity.token].nsColor) } }.forEach { range, color in
                layout.addRenderingAttribute(.underlineStyle, value: look.metrics.diagnosticUnderline.rawValue, for: range)
                layout.addRenderingAttribute(.underlineColor, value: color, for: range)
            }
            find?.matches.overlapping(fragment, at: \.self).compactMap { match in covered(match).map { ($0, (match == find?.active ? appearance.activeFindMatch : appearance.findMatch).nsColor) } }
                .forEach { range, color in layout.addRenderingAttribute(.backgroundColor, value: color, for: range) }
        case (_, _): return
        }
    }

    // --- [CLEANUP]

    func detach() {
        highlighting.detach()
        look = nil
        layout.renderingAttributesValidator = nil
        content.delegate = nil
        content.textStorage?.delegate = nil
    }
}

struct EditorContents: Equatable {
    var lines = CodeLineIndex()
    var folds = Set<Range<Int>>()
    var problems = CodeDiagnosticIndex()
}
