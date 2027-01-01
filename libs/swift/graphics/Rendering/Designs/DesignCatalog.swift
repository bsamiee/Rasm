internal import Algorithms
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
    private var files: [URL: Result<any Sendable, RenderingError>] = [:]
}

extension DesignCatalog {
    public init(dictionaryLiteral types: (String, Any.Type)...) { self.init(types) }

    public init(_ types: [Any.Type], under scope: Any.Type? = nil) {
        let prefix = scope.map { Self.name(of: $0) + "_" } ?? ""
        self.init(types.map { type in (prefix + Self.name(of: type), type) })
    }

    package init(opened files: [URL: Result<any Sendable, RenderingError>]) { self.init(types: [:], files: files) }
    private init(_ types: [(String, Any.Type)]) { self.types = OrderedDictionary(types) { first, _ in first } }

    public static func + (left: consuming Self, right: Self) -> Self {
        left += right
        return left
    }

    public static func += (left: inout Self, right: Self) {
        left.types.merge(right.types) { first, _ in first }
        left.files.merge(right.files) { first, _ in first }
    }

    public var names: [String] { Array(types.keys) }
    var registrations: Self { Self(types: types) }

    public subscript(name: String) -> Any.Type? { types[name] }

    func file(at url: URL) throws(RenderingError) -> (any Sendable)? { try files[url]?.get() }

    mutating func tag(of type: Any.Type) -> String {
        switch types.elements.first(where: { $0.value == type }) {
        case let pair?: return pair.key
        case nil:
            let name = DesignParts.unused(Self.name(of: type), among: types.keys)
            types[name] = type
            return name
        }
    }

    private static func name(of type: Any.Type) -> String {
        let words = String(describing: type).prefix { letter in letter != "<" }
        return words.chunked { prior, next in !next.isUppercase || prior.lowercased().last?.isLowercase != true }.map { $0.lowercased() }.joined(separator: "_")
    }
}
