private import Concurrency
private import Containers
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorHighlighting {
    struct Damage {
        var layout = RangeSet<Int>()
        var ink = RangeSet<Int>()
    }

    private struct Request: Hashable, Sendable {
        let version: EditorDocumentVersion
        let provider: CodeHighlighter.ID
    }

    private struct Work: Identifiable, Sendable {
        let id = UUID()
        let request: Request
        let source: String
        let mode: EditorHost.Mode
    }

    private enum Highlight: Sendable {
        case code([CodeSyntaxSpan])
        case markdown(MarkdownSourceRendering)

        func following(_ edit: EditorSourceEdit, documentLength: Int) -> Self {
            switch self {
            case .code(let spans): .code(spans.following(edit, documentLength: documentLength))
            case .markdown(let markdown): .markdown(markdown.following(edit, documentLength: documentLength))
            }
        }
    }

    private struct Display {
        let highlight: Highlight
        let request: Request
        var isShifted = false
    }

    var stylesSpans = false
    var onChange: (@MainActor () -> Void)?
    private var shown: Display?
    private var damage = Damage()
    private var requested: Request?
    private var awaited: Work.ID?
    private var cache = BoundedCache<Request, Highlight>(capacity: 16)
    private var parsed: (provider: CodeHighlighter.ID, blocks: [MarkdownBlock: MarkdownSourceRendering])?
    private var worker: Worker<Work>?

    var spans: [CodeSyntaxSpan] {
        switch shown?.highlight {
        case .code(let spans): spans
        case .markdown(let markdown): markdown.spans
        case nil: []
        }
    }

    var markdownRuns: [MarkdownSourceRendering.Run] {
        switch shown?.highlight {
        case .markdown(let markdown): markdown.runs
        case .code, nil: []
        }
    }

    func takeDamage() -> Damage { exchange(&damage, with: Damage()) }

    func target(at offset: Int, in version: EditorDocumentVersion, of provider: CodeHighlighter.ID?) -> MarkdownEditingConfiguration.Link? {
        let isCurrent = shown.map { shown in !shown.isShifted && shown.request.version == version && shown.request.provider == provider } ?? false
        return (isCurrent ? markdownRuns : []).first { run in NSLocationInRange(offset, run.range) }?.target
    }

    // --- [REQUESTS]

    func update(for document: EditorDocument, mode: EditorHost.Mode, isParked: Bool) {
        let next = mode.provider.map { provider in Request(version: document.version, provider: provider) }
        let isKept = next.map { next in shown?.request.provider == next.provider && shown?.request.version.isSameLineage(as: next.version) == true } ?? false
        (isKept ? nil : shown).map { _ in publish(nil) }
        switch isParked ? nil : next {
        case requested: ()
        case let wanted: begin(wanted, source: document.text, mode: mode)
        }
    }

    private func begin(_ request: Request?, source: String, mode: EditorHost.Mode) {
        let held = request.flatMap { request in cache[request].map { highlight in Display(highlight: highlight, request: request) } }
        let work = held == nil ? request.map { request in Work(request: request, source: source, mode: mode) } : nil
        (requested, awaited) = (request, work?.id)
        held.map { held in publish(held) }
        work.map(schedule)
    }

    private func schedule(_ work: Work) {
        let active = worker ?? Worker(name: "Editor highlighting", bufferingPolicy: .bufferingNewest(1)) { [weak self] work in await self?.render(work) }
        worker = active
        active.yield(work)
    }

    private func render(_ work: Work) async {
        let outcome = awaited == work.id ? await highlight(work) : nil
        switch outcome {
        case (let highlight, let blocks)? where awaited == work.id:
            awaited = nil
            parsed = blocks.map { blocks in (work.request.provider, blocks) } ?? parsed
            cache[work.request] = highlight
            publish(highlight.map { highlight in Display(highlight: highlight, request: work.request) })
            onChange?()
        case .some, nil: ()
        }
    }

    private func highlight(_ work: Work) async -> (highlight: Highlight?, blocks: [MarkdownBlock: MarkdownSourceRendering]?) {
        switch work.mode {
        case .code(let provider):
            let spans = await provider?.spans(of: work.source)
            return (spans.map(Highlight.code), nil)
        case .markdown(let configuration):
            let known = parsed.flatMap { parsed in parsed.provider == configuration.id ? parsed.blocks : nil } ?? [:]
            let (rendering, blocks) = await MarkdownSourceRendering.render(work.source, configuration: configuration, reusing: known)
            return (.markdown(rendering), blocks)
        }
    }

    // --- [DISPLAY]

    func follow(_ edit: EditorSourceEdit?, documentLength: Int) {
        (requested, awaited) = (nil, nil)
        switch edit {
        case let edit?:
            damage = Damage(layout: edit.translate(damage.layout), ink: edit.translate(damage.ink))
            shown = shown.map { shown in Display(highlight: shown.highlight.following(edit, documentLength: documentLength), request: shown.request, isShifted: true) }
        case nil: publish(nil)
        }
    }

    func detach() {
        worker.take()?.cancel()
        cache.removeAll()
        (requested, awaited, parsed, shown, onChange) = (nil, nil, nil, nil, nil)
    }

    private func publish(_ next: Display?) {
        let (runsBefore, spansBefore) = (markdownRuns, spans)
        shown = next
        let changedSpans = Self.changed(from: spansBefore, to: spans, range: \.range)
        damage.layout.formUnion(Self.changed(from: runsBefore, to: markdownRuns, range: \.range))
        damage.layout.formUnion(stylesSpans ? changedSpans : RangeSet())
        damage.ink.formUnion(changedSpans)
    }

    private static func changed<Run: Hashable>(from before: [Run], to after: [Run], range: (Run) -> NSRange) -> RangeSet<Int> {
        let shared = min(before.count, after.count)
        let prefix = (0..<shared).first { index in before[index] != after[index] } ?? shared
        let suffix = (0..<(shared - prefix)).first { offset in before[before.count - 1 - offset] != after[after.count - 1 - offset] } ?? shared - prefix
        let changed = Set(before[prefix..<(before.count - suffix)]).symmetricDifference(after[prefix..<(after.count - suffix)])
        return RangeSet(changed.map { run in range(run).lowerBound..<range(run).upperBound })
    }
}
