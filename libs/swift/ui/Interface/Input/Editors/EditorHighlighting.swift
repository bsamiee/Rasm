private import Containers
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EditorHighlighting {
    private struct Request: Hashable, Sendable {
        let version: EditorDocumentVersion
        let provider: UUID
    }

    private enum Highlight: Sendable {
        case code([CodeSyntaxSpan])
        case markdown(MarkdownSourceRendering)
    }

    private var request: Request?
    private var task: Task<Void, Never>?
    private var result: Highlight?
    private var cache = BoundedCache<Request, Highlight>(capacity: 16)
    private var needsMarkdownLayout = false

    isolated deinit { task?.cancel() }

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

    func takeMarkdownLayout() -> Bool { exchange(&needsMarkdownLayout, with: false) }

    func shift(by edit: EditorSourceEdit, documentLength: Int) {
        task.take()?.cancel()
        result =
            switch result {
            case .code(let spans): .code(spans.shifted(by: edit, documentLength: documentLength))
            case .markdown(let markdown): .markdown(markdown.shifted(by: edit, documentLength: documentLength))
            case nil: nil
            }
    }

    func update(for document: EditorDocument, mode: EditorHost.Mode, isParked: Bool, onChange: @escaping @MainActor () -> Void) {
        let next = mode.provider.map { Request(version: document.version, provider: $0) }
        switch (next, isParked) {
        case (nil, _): clear()
        case (.some, true):
            task.take()?.cancel()
            request = nil
        case (let key?, false) where request != key:
            task.take()?.cancel()
            let previous = exchange(&request, with: key)
            switch cache.value(forKey: key) {
            case let cached?:
                publish(cached)
                onChange()
            case nil:
                let sameLineage = previous.map { $0.version.isSameLineage(as: key.version) && $0.provider == key.provider } ?? false
                (sameLineage ? nil : self)?.publish(nil)
                let source = document.content.string
                task = Task { [weak self, weak document] in
                    let resolved: Highlight? =
                        switch mode {
                        case .code(let provider): await provider?.render(source).flatMap { $0.matches(source) ? .code($0.renderingSpans) : nil }
                        case .markdown(let configuration): .markdown(await MarkdownSourceRendering.render(source, configuration: configuration))
                        }
                    switch self {
                    case let owner? where !Task.isCancelled && owner.request == key && document?.version == key.version:
                        owner.task = nil
                        resolved.map { owner.cache[key] = $0 }
                        owner.publish(resolved)
                        onChange()
                    default: ()
                    }
                }
            }
        case (.some, false): ()
        }
    }

    private func publish(_ value: Highlight?) {
        result = value
        needsMarkdownLayout =
            switch value {
            case .markdown: true
            case .code, nil: false
            }
    }

    func clear() {
        task.take()?.cancel()
        request = nil
        result = nil
        needsMarkdownLayout = false
    }

    func detach() {
        clear()
        cache.removeAll()
    }
}
