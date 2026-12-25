private import Concurrency
private import Containers
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorHighlighting {
    private struct Request: Hashable, Sendable {
        let version: EditorDocumentVersion
        let provider: UUID
    }

    private struct Work: Sendable {
        let request: Request
        let source: String
        let mode: EditorHost.Mode
        let onChange: @MainActor @Sendable () -> Void
    }

    private enum Highlight: Sendable {
        case code([CodeSyntaxSpan])
        case markdown(MarkdownSourceRendering)
    }

    private var request: Request?
    private var awaited: Request?
    private var result: Highlight?
    private var cache = BoundedCache<Request, Highlight>(capacity: 16)
    private var parsed: (provider: UUID, blocks: [MarkdownBlock: MarkdownSourceRendering])?
    private var restyled = RangeSet<Int>()
    private lazy var worker = Worker<Work>(name: "Editor highlighting", bufferingPolicy: .bufferingNewest(1)) { [weak self] work in await self?.render(work) }

    var spans: [CodeSyntaxSpan] {
        switch result {
        case .code(let spans): spans
        case .markdown(let markdown): markdown.spans
        case nil: []
        }
    }

    var markdownRuns: [MarkdownSourceRendering.Run] {
        switch result {
        case .markdown(let markdown): markdown.runs
        case .code, nil: []
        }
    }

    func takeRestyled() -> RangeSet<Int> { exchange(&restyled, with: RangeSet()) }

    func shift(by edit: EditorSourceEdit, documentLength: Int) {
        awaited = nil
        restyled = restyled.isEmpty ? restyled : RangeSet(0..<documentLength)
        result =
            switch result {
            case .code(let spans): .code(spans.following(edit, documentLength: documentLength))
            case .markdown(let markdown): .markdown(markdown.following(edit, documentLength: documentLength))
            case nil: nil
            }
    }

    func update(for document: EditorDocument, mode: EditorHost.Mode, isParked: Bool, onChange: @escaping @MainActor @Sendable () -> Void) {
        let next = mode.provider.map { Request(version: document.version, provider: $0) }
        switch (next, isParked) {
        case (nil, _): clear()
        case (.some, true): (request, awaited) = (nil, nil)
        case (let key?, false) where request != key:
            let previous = exchange(&request, with: key)
            switch cache[key] {
            case let cached?:
                awaited = nil
                publish(cached)
                onChange()
            case nil:
                let sameLineage = previous.map { $0.version.isSameLineage(as: key.version) && $0.provider == key.provider } ?? false
                (sameLineage ? nil : self)?.publish(nil)
                awaited = key
                worker.yield(Work(request: key, source: document.content.string, mode: mode, onChange: onChange))
            }
        case (.some, false): ()
        }
    }

    private func render(_ work: Work) async {
        let resolved = await highlight(work)
        switch awaited {
        case work.request:
            awaited = nil
            resolved.map { cache[work.request] = $0 }
            publish(resolved)
            work.onChange()
        default: ()
        }
    }

    private func highlight(_ work: Work) async -> Highlight? {
        switch work.mode {
        case .code(let provider): return await provider?.render(work.source).flatMap { snapshot in snapshot.matches(work.source) ? .code(snapshot.renderingSpans) : nil }
        case .markdown(let configuration):
            let known = parsed.flatMap { parsed in parsed.provider == configuration.id ? parsed.blocks : nil } ?? [:]
            let (rendering, blocks) = await MarkdownSourceRendering.render(work.source, configuration: configuration, reusing: known)
            parsed = (configuration.id, blocks)
            return .markdown(rendering)
        }
    }

    private func publish(_ value: Highlight?) {
        let before = markdownRuns
        result = value
        let ranges = Set(before).symmetricDifference(markdownRuns).map { run in run.range.lowerBound..<run.range.upperBound }
        restyled.formUnion(RangeSet(ranges))
    }

    func clear() {
        (request, awaited) = (nil, nil)
        result = nil
        restyled = RangeSet()
    }

    func detach() {
        clear()
        cache.removeAll()
        parsed = nil
    }
}
