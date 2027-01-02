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

    private struct Display {
        let highlight: SourceRendering
        let request: Request
        var isShifted = false
    }

    var stylesSpans = false
    var onChange: (@MainActor () -> Void)?
    private var shown: Display?
    private var damage = Damage()
    private var scheduled: (request: Request, pending: Work.ID?)?
    private var cache = BoundedCache<Request, SourceRendering>()
    private var parsed: (provider: CodeHighlighter.ID, blocks: [MarkdownBlock: SourceRendering])?
    private var worker: Worker<Work>?

    var spans: [CodeSyntaxSpan] { shown?.highlight.spans ?? [] }
    var markdownRuns: [SourceRendering.Run] { shown?.highlight.runs ?? [] }

    func takeDamage() -> Damage { exchange(&damage, with: Damage()) }

    func target(at offset: Int, in version: EditorDocumentVersion, of provider: CodeHighlighter.ID?) -> MarkdownEditingConfiguration.Link? {
        let isCurrent = shown.map { shown in !shown.isShifted && shown.request.version == version && shown.request.provider == provider } ?? false
        return (isCurrent ? markdownRuns : []).first { run in NSLocationInRange(offset, run.range) }?.target
    }

    // --- [REQUESTS]

    func update(for document: EditorDocument, mode: EditorHost.Mode, isParked: Bool, behavior: EditorBehavior = .init()) {
        cache.capacity = behavior.highlightCacheCapacity
        let next = mode.provider.map { provider in Request(version: document.version, provider: provider) }
        let isKept = next.map { next in shown?.request.provider == next.provider && shown?.request.version.isSameLineage(as: next.version) == true } ?? false
        parsed = parsed?.provider == mode.provider ? parsed : nil
        let display = isKept ? shown : nil
        switch (isParked, next) {
        case (true, _), (_, nil):
            scheduled = nil
            publish(display)
        case (false, scheduled?.request): return
        case (false, let request?):
            switch cache[request] {
            case let held?:
                scheduled = (request, nil)
                publish(Display(highlight: held, request: request))
            case nil:
                let work = Work(request: request, source: document.text, mode: mode)
                scheduled = (request, work.id)
                publish(display)
                let active = worker ?? Worker(name: String(reflecting: Self.self), bufferingPolicy: .bufferingNewest(1)) { [weak self] work in await self?.render(work) }
                worker = active
                active.yield(work)
            }
        }
    }

    private func render(_ work: Work) async {
        switch scheduled?.pending {
        case work.id?:
            let (highlight, blocks) = await self.highlight(work)
            switch scheduled?.pending {
            case work.id?:
                scheduled = (work.request, nil)
                parsed = blocks.map { (work.request.provider, $0) }
                cache[work.request] = highlight
                publish(highlight.map { Display(highlight: $0, request: work.request) })
                onChange?()
            default: return
            }
        default: return
        }
    }

    private func highlight(_ work: Work) async -> (highlight: SourceRendering?, blocks: [MarkdownBlock: SourceRendering]?) {
        switch work.mode {
        case .code(let provider):
            let spans = await provider?.spans(of: work.source)
            return (spans.map { spans in SourceRendering(runs: [], spans: spans) }, nil)
        case .markdown(let configuration):
            let (rendering, blocks) = await SourceRendering.render(work.source, configuration: configuration, reusing: parsed?.blocks ?? [:])
            return (rendering, blocks)
        }
    }

    // --- [DISPLAY]

    func follow(_ edit: EditorSourceEdit?, documentLength: Int) {
        scheduled = nil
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
        (scheduled, parsed, shown, onChange) = (nil, nil, nil, nil)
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
