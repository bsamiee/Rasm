internal import Algorithms
public import Foundation
internal import JavaScriptCore
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct CodeHighlighter: Sendable {
    struct ID: Hashable, Sendable {
        var source = UUID()
        var language: String?
    }

    public static let standard = Self(script: HighlightScript.bundled)

    private(set) var id = ID()
    private let provide: @Sendable (String?, String) async -> CodeSyntaxSnapshot?

    public init(_ highlight: @escaping @Sendable (String?, String) async -> CodeSyntaxSnapshot?) { provide = highlight }

    public init(script: URL?, limit: Int = 500_000) {
        let script = HighlightScript(script, limit: limit)
        self.init { language, code in await script.snapshot(of: code, language: language) }
    }

    public func language(_ language: String) -> Self {
        var highlighter = self
        highlighter.id.language = language
        return highlighter
    }

    @concurrent func spans(of code: String, language: String? = nil) async -> [CodeSyntaxSpan]? {
        await provide(language ?? id.language, code).flatMap { snapshot in snapshot.matches(code) ? snapshot.renderingSpans : nil }
    }
}

public struct CodeSyntaxSnapshot: Equatable, Sendable {
    private struct Resolution {
        private var active: [CodeSyntaxSpan] = []
        private var place = 0
        private(set) var runs: [CodeSyntaxSpan] = []

        mutating func advance(to end: Int, opening next: CodeSyntaxSpan? = nil) {
            let expired = Array(active.suffix { span in span.range.upperBound <= end }.reversed())
            active.removeLast(expired.count)
            (expired + active.suffix(1)).forEach { span in extend(span.role, to: min(span.range.upperBound, end)) }
            place = end
            active += next.map { span in [span] } ?? []
        }

        private mutating func extend(_ role: SyntaxRole, to end: Int) {
            let start = runs.last.flatMap { run in run.role == role && run.range.upperBound == place ? run.range.location : nil }
            let shown = end > place ? [CodeSyntaxSpan(range: NSRange((start ?? place)..<end), role: role)] : []
            runs.replaceSubrange((runs.endIndex - (start == nil || shown.isEmpty ? 0 : 1))..., with: shown)
            place = max(place, end)
        }
    }

    public let source: String
    public let renderingSpans: [CodeSyntaxSpan]

    public init(source: String, spans: [CodeSyntaxSpan]) {
        let text = source as NSString
        let ordered = spans.filter { span in
            span.range.length > 0 && span.range.clamped(in: text.length) == span.range && [span.range.lowerBound, span.range.upperBound].allSatisfy(text.isScalarBoundary)
        }.sorted { first, second in first.range.location < second.range.location }
        var resolution = Resolution()
        ordered.forEach { span in resolution.advance(to: span.range.location, opening: span) }
        resolution.advance(to: text.length)
        self.source = source
        renderingSpans = resolution.runs
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.renderingSpans == rhs.renderingSpans && lhs.matches(rhs.source) }

    func matches(_ text: String) -> Bool { source.hasSameBytes(as: text) }
}

@MemberwiseInit(.public) public struct CodeSyntaxSpan: Hashable, Sendable {
    public let range: NSRange
    public let role: SyntaxRole
}

private actor HighlightScript {
    static let bundled = Bundle.module.url(forResource: "highlight.min", withExtension: "js", subdirectory: "highlightjs")

    private static let walk = """
        (code, language) => {
            const spans = []
            const walk = (node, start) => {
                const slot = node.scope ? spans.push(node.scope, start, 0) - 1 : 0
                const end = node.children.reduce((at, child) => typeof child !== 'string' ? walk(child, at) : code.startsWith(child, at) ? at + child.length : NaN, start)
                slot && (spans[slot] = end - start)
                return end
            }
            const result = hljs.getLanguage(language) && hljs.highlight(code, { language, ignoreIllegals: true })
            return !result || !result.errorRaised && walk(result._emitter.rootNode, 0) === code.length ? spans : null
        }
        """

    private let script: URL?
    private let limit: Int
    private lazy var context = JSContext()

    private lazy var walk: JSValue? = {
        let library = script.flatMap { url in FileManager.default.contents(atPath: url.path(percentEncoded: false)) }.map { data in String(decoding: data, as: UTF8.self) }
        return library.flatMap { source in answer { context in context.evaluateScript(source) } }.flatMap { _ in answer { context in context.evaluateScript(Self.walk) } }
    }()

    init(_ script: URL?, limit: Int) { (self.script, self.limit) = (script, limit) }

    func snapshot(of code: String, language: String?) -> CodeSyntaxSnapshot? {
        let label = Task.isCancelled || code.utf16.count > limit ? nil : language?.split(whereSeparator: \.isWhitespace).first.map { word in word.lowercased() }
        let fields = label.flatMap { label in answer { _ in walk?.call(withArguments: [code, label]) } }
        let spans = fields.flatMap { fields in fields.isArray ? fields.toArray() : nil }.flatMap(Self.spans)
        return Task.isCancelled ? nil : spans.map { spans in CodeSyntaxSnapshot(source: code, spans: spans) }
    }

    private func answer(_ request: (JSContext) -> JSValue?) -> JSValue? {
        context.flatMap { context in
            context.exception = nil
            let value = request(context)
            return context.exception == nil ? value : nil
        }
    }

    private static func spans(in fields: [Any]) -> [CodeSyntaxSpan]? {
        let nodes = fields.chunks(ofCount: 3).map { node -> (scope: String, range: NSRange)? in
            switch (node.first as? String, node.dropFirst().first as? Int, node.dropFirst(2).first as? Int) {
            case (let scope?, let start?, let length?): (scope, NSRange(location: start, length: length))
            case (nil, _, _), (_, nil, _), (_, _, nil): nil
            }
        }
        let complete = nodes.compactMap(\.self)
        return complete.count == nodes.count ? complete.compactMap { node in SyntaxRole(scope: node.scope).map { role in CodeSyntaxSpan(range: node.range, role: role) } } : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [CodeSyntaxSpan] {
    func following(_ edit: EditorSourceEdit, documentLength: Int) -> Self {
        compactMap { span in edit.following(span.range, documentLength: documentLength).map { range in CodeSyntaxSpan(range: range, role: span.role) } }
    }
}

extension SyntaxRole {
    fileprivate init?(scope: String) {
        switch scope {
        case "keyword", "literal", "name", "section": self = .keyword
        case "built_in", "title.function", "title.function.invoke": self = .function
        case "title", "title.class", "title.class.inherited", "type": self = .type
        case "variable", "params", "template-variable", "property", "variable.language", "variable.constant": self = .variable
        case "string", "regexp", "char.escape", "link", "addition": self = .string
        case "number", "symbol", "bullet": self = .number
        case "comment", "quote", "doctag", "deletion": self = .comment
        case "operator": self = .operator
        case "punctuation", "tag", "template-tag": self = .punctuation
        case "attr", "attribute", "selector-class", "selector-id", "selector-attr", "selector-pseudo", "selector-tag": self = .attribute
        case "meta", "meta.prompt": self = .macro
        case "subst", "code", "emphasis", "strong", "formula": self = .plain
        default: return nil
        }
    }
}
