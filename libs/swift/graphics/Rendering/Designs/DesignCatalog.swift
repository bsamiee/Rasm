package import Foundation
internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct DesignCatalog: ExpressibleByDictionaryLiteral, Sendable {
    package static let fields: Self = [
        "field_combination": field_combination.self, "field_noise": field_noise.self, "field_ornament": field_ornament.self, "field_picture": field_picture.self, "field_pressing": field_pressing.self,
        "field_ramp": field_ramp.self, "field_scatter": field_scatter.self, "field_shape": field_shape.self, "field_stroke": field_stroke.self, "field_time": field_time.self,
        "field_touches": field_touches.self, "field_value": field_value.self
    ]

    private var types: OrderedDictionary<String, Any.Type>
    private var files: [URL: Result<any Sendable, RenderingError>]

    private init(_ types: OrderedDictionary<String, Any.Type>, files: [URL: Result<any Sendable, RenderingError>] = [:]) { (self.types, self.files) = (types, files) }

    public init(dictionaryLiteral types: (String, Any.Type)...) { self.init(OrderedDictionary(types) { first, _ in first }) }

    package init(opened files: [URL: Result<any Sendable, RenderingError>]) { self.init([:], files: files) }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesignCatalog {
    public var names: [String] { Array(types.keys) }

    public subscript(name: String) -> Any.Type? { types[name] }

    internal func file(at url: URL) throws(RenderingError) -> (any Sendable)? { try files[url]?.get() }

    internal func tag(of type: Any.Type) -> (name: String, type: String?) {
        let words = String(describing: type).prefix { letter in letter != "<" }
        let own = words.reduce("") { name, letter in name + (letter.isUppercase && name.last?.isLowercase == true ? "_" : "") + letter.lowercased() }
        return types.elements.first { _, listed in listed == type }.map { name, _ -> (name: String, type: String?) in (name, nil) } ?? (own, _mangledTypeName(type))
    }
}
