package import Foundation
internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct DesignCatalog: ExpressibleByDictionaryLiteral, Sendable {
    package static let fields = Self([
        field_combination.self, field_noise.self, field_ornament.self, field_picture.self, field_pressing.self, field_ramp.self, field_scatter.self, field_shape.self, field_stroke.self,
        field_time.self, field_touches.self, field_value.self
    ])

    private var types: OrderedDictionary<String, Any.Type>
    private var files: [URL: Result<any Sendable, RenderingError>]

    private init(_ types: [(String, Any.Type)], files: [URL: Result<any Sendable, RenderingError>] = [:]) {
        self.types = OrderedDictionary(types) { first, _ in first }
        self.files = files
    }

    public init(dictionaryLiteral types: (String, Any.Type)...) { self.init(types) }

    public init(_ types: [Any.Type], under scope: Any.Type? = nil) {
        let prefix = scope.map { Self.name(of: $0) + "_" } ?? ""
        self.init(types.map { type in (prefix + Self.name(of: type), type) })
    }

    package init(opened files: [URL: Result<any Sendable, RenderingError>]) { self.init([], files: files) }

    public static func + (left: Self, right: Self) -> Self {
        var joined = left
        joined += right
        return joined
    }

    public static func += (left: inout Self, right: Self) {
        left.types.merge(right.types) { first, _ in first }
        left.files.merge(right.files) { first, _ in first }
    }
}

extension DesignCatalog {
    public var names: [String] { Array(types.keys) }

    public subscript(name: String) -> Any.Type? { types[name] }

    func file(at url: URL) throws(RenderingError) -> (any Sendable)? { try files[url]?.get() }

    var registrations: Self { Self(Array(types.elements)) }

    mutating func tag(of type: Any.Type) -> String {
        switch types.elements.first(where: { $0.value == type }) {
        case let pair?: return pair.key
        case nil:
            let stem = Self.name(of: type)
            let name = DesignParts.unused(stem, among: Set(types.keys))
            types[name] = type
            return name
        }
    }

    private static func name(of type: Any.Type) -> String {
        let words = String(describing: type).prefix { letter in letter != "<" }
        return words.reduce("") { name, letter in name + (letter.isUppercase && name.last?.isLowercase == true ? "_" : "") + letter.lowercased() }
    }
}
