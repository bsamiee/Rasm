internal import Algorithms
public import Foundation
internal import JavaScriptCore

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

    func highlight(_ language: String?, _ code: String) async -> CodeSyntaxSnapshot? { await provide(language ?? id.language, code) }

    @concurrent func render(_ source: String) async -> CodeSyntaxSnapshot? { await highlight(nil, source) }
}

private actor HighlightScript {
    static let bundled = Bundle.module.url(forResource: "highlight.min", withExtension: "js", subdirectory: "highlightjs")

    private static let walk = """
        (code, language) => {
            const spans = []
            const walk = (node, scope, start) => node.children.reduce((at, child) => {
                const end = typeof child === 'string' ? at + child.length : walk(child, child.scope ?? scope, at)
                typeof child === 'string' && scope && spans.push(scope, at, child.length)
                return end
            }, start)
            return hljs.getLanguage(language) ? (walk(hljs.highlight(code, { language, ignoreIllegals: true })._emitter.rootNode, null, 0), spans) : []
        }
        """

    private let script: URL?
    private let limit: Int
    private lazy var spans: JSValue? = {
        let context = JSContext()
        let library = script.flatMap { url in FileManager.default.contents(atPath: url.path(percentEncoded: false)) }.map { data in String(decoding: data, as: UTF8.self) }
        return library.flatMap { source in (context?.evaluateScript(source), context?.evaluateScript(Self.walk)).1 }
    }()

    init(_ script: URL?, limit: Int) { (self.script, self.limit) = (script, limit) }

    func snapshot(of code: String, language: String?) -> CodeSyntaxSnapshot? {
        let label = Task.isCancelled || code.utf16.count > limit ? nil : language?.split(whereSeparator: \.isWhitespace).first.map { word in word.lowercased() }
        let values = label.flatMap { label in spans?.call(withArguments: [code, label])?.toArray() }
        return values.map { values in CodeSyntaxSnapshot(source: code, spans: values.chunks(ofCount: 3).compactMap(Self.span)) }
    }

    private static func span(_ fields: ArraySlice<Any>) -> CodeSyntaxSpan? {
        let (scope, start, length) = (fields.first as? String, fields.dropFirst().first as? Int, fields.last as? Int)
        return scope.flatMap(SyntaxRole.init(scope:)).flatMap { role in start.flatMap { start in length.map { length in CodeSyntaxSpan(range: NSRange(location: start, length: length), role: role) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
