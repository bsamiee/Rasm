internal import Algorithms
internal import CasePathsCore
internal import Color
public import Encoding
internal import Foundation
internal import MemberwiseInit
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DesignTokens: Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Token: Hashable, Sendable {
        public var type: String? = nil
        public var value: JSONValue

        fileprivate var target: String? { value.string.flatMap(DesignTokens.path(of:)) }
    }

    fileprivate enum Key: String {
        case value = "$value"
        case type = "$type"
        case root = "$root"
        case extends = "$extends"
        case reference = "$ref"
        case extensions = "$extensions"
    }

    public static let contentType = UTType(filenameExtension: "tokens") ?? .json
    public static let maximumGroups = 1 << 16
    public static var identifier: String { Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName }

    public var tokens: [String: Token] = [:]
    public var extensions: [String: JSONValue] = [:]

    public subscript(path: String) -> Token? {
        tokens[path].flatMap { first in
            let references = sequence(first: first) { token in token.target.flatMap { target in tokens[target] }.map { next in Token(type: token.type ?? next.type, value: next.value) } }
            return references.prefix(tokens.count).first { token in token.target == nil }
        }
    }

    // --- [DECODING]

    public init(from decoder: any Decoder) throws(any Error) {
        let root = try JSONValue(from: decoder)
        var groups = Self.maximumGroups
        let expanded = Self.expanded(root, in: root, remaining: &groups)
        switch groups {
        case 0...: self.init(tokens: Dictionary(Self.leaves(of: expanded, at: [], type: nil)) { _, last in last }, extensions: root[.extensions]?.object ?? [:])
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Groups extend each other into more than \(Self.maximumGroups)"))
        }
    }

    private static func path(of reference: String) -> String? {
        switch reference {
        case _ where reference.hasPrefix("{") && reference.hasSuffix("}"): return String(reference.dropFirst().dropLast())
        case _ where reference.hasPrefix("#/"):
            let names = reference.dropFirst(2).split(separator: "/").filter { name in name != Key.value.rawValue }
            return names.map { name in name.replacing("~1", with: "/").replacing("~0", with: "~") }.joined(separator: ".")
        default: return nil
        }
    }

    private static func expanded(_ node: JSONValue, in root: JSONValue, through seen: Set<String> = [], remaining: inout Int) -> JSONValue {
        remaining -= 1
        switch (node.object, remaining) {
        case (let fields?, 0...) where node[.value] == nil:
            let path = node[.extends]?.string.flatMap(Self.path(of:)).flatMap { path in seen.contains(path) ? nil : path }
            let base = path.flatMap { path in
                let group = path.split(separator: ".").reduce(Optional(root)) { group, name in group?[String(name)] }
                return group.map { expanded($0, in: root, through: seen.union([path]), remaining: &remaining) }
            }
            let own = JSONValue.object(fields.filter { name, _ in name != Key.extends.rawValue }.mapValues { field in expanded(field, in: root, through: seen, remaining: &remaining) })
            return base.map { base in merged(own, over: base) } ?? own
        default: return node
        }
    }

    private static func merged(_ own: JSONValue, over base: JSONValue) -> JSONValue {
        switch (own.object, base.object) {
        case (let fields?, let held?) where own[.value] == nil && base[.value] == nil: .object(held.merging(fields) { held, own in merged(own, over: held) })
        default: own
        }
    }

    private static func leaves(of node: JSONValue, at path: [String], type inherited: String?) -> [(String, Token)] {
        let type = node[.type]?.string
        switch node[.value] ?? node[.reference] {
        case let value?:
            let isReference = value.string.flatMap(Self.path(of:)) != nil
            return [(path.joined(separator: "."), Token(type: type ?? (isReference ? nil : inherited), value: value))]
        case nil:
            let members: [String: JSONValue] = (node.object ?? [:]).filter { name, _ in !name.hasPrefix("$") || name == Key.root.rawValue }
            return members.flatMap { name, child in leaves(of: child, at: path + [name], type: type ?? inherited) }
        }
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws(any Error) {
        let prefixes = Set(tokens.keys.lazy.flatMap { path in path.indices.lazy.filter { path[$0] == "." }.map { path[..<$0] } })
        let members = tokens.map { path, token in
            let reference = token.target.flatMap { target in tokens[target] != nil && prefixes.contains(target[...]) ? JSONValue.string("{\(target).\(Key.root.rawValue)}") : nil }
            return (path: path.split(separator: ".")[...], token: Token(type: token.type, value: reference ?? token.value))
        }
        let groups = try Self.groups(members, at: encoder.codingPath)
        let extensions: [String: JSONValue] = extensions.isEmpty ? [:] : [Key.extensions.rawValue: .object(extensions)]
        try groups.merging(extensions) { _, own in own }.encode(to: encoder)
    }

    private static func groups(_ members: [(path: ArraySlice<Substring>, token: Token)], at path: [any CodingKey]) throws(EncodingError) -> [String: JSONValue] {
        func name(_ parts: ArraySlice<Substring>) -> String { parts.first.map(String.init) ?? Key.root.rawValue }
        return try Dictionary(grouping: members) { name($0.path) }.mapValues { members throws(EncodingError) in
            switch members.first {
            case let only? where members.count == 1 && only.path.count <= 1:
                let type: [String: JSONValue] = only.token.type.map { type in [Key.type.rawValue: .string(type)] } ?? [:]
                return .object(type.merging([Key.value.rawValue: only.token.value]) { _, value in value })
            case let first? where members.contains(where: { !$0.path.isEmpty }):
                let key = StringCodingKey(stringValue: name(first.path))
                return .object(try groups(members.map { member in (path: member.path.dropFirst(), token: member.token) }, at: path + [key]))
            default: throw .invalidValue(members.map(\.token), .init(codingPath: path, debugDescription: "Multiple values for the same token"))
            }
        }
    }
}

private enum ColorSpace: String {
    case srgb
    case linear = "srgb-linear"
    case displayP3 = "display-p3"
    case a98 = "a98-rgb"
    case proPhoto = "prophoto-rgb"
    case rec2020
    case oklab
    case oklch
    case xyz = "xyz-d65"

    func color(_ components: SIMD3<Double>) -> PerceptualColor {
        switch self {
        case .srgb: PerceptualColor(gamut: .sRGB, encoded: components)
        case .linear: PerceptualColor(gamut: .sRGB, linear: components)
        case .displayP3: PerceptualColor(gamut: .displayP3, encoded: components)
        case .a98: PerceptualColor(gamut: .a98RGB, encoded: components)
        case .proPhoto: PerceptualColor(gamut: .proPhoto, encoded: components)
        case .rec2020: PerceptualColor(gamut: .rec2020, encoded: components)
        case .oklab: PerceptualColor(oklab: components)
        case .oklch: PerceptualColor(oklch: .init(lightness: components.x, chroma: components.y, hue: components.z))
        case .xyz: PerceptualColor(xyz: components)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue { fileprivate subscript(key: DesignTokens.Key) -> Self? { self[key.rawValue] } }

extension PerceptualColor {
    fileprivate init?(token: JSONValue) {
        let values = token["components"]?.array ?? []
        let components = values.compactMap { component in component == .string("none") ? 0 : component.double }
        let color: Self? =
            switch token["colorSpace"]?.string.flatMap(ColorSpace.init(rawValue:)) {
            case let space? where components.count == SIMD3<Double>.scalarCount && components.count == values.count: space.color(SIMD3(components))
            default: (token["hex"] ?? token).string.flatMap { hex in Self(hex: hex) }
            }
        switch color {
        case let color?: self = token["alpha"]?.double.map(color.withAlpha) ?? color
        case nil: return nil
        }
    }

    fileprivate var token: JSONValue {
        let color = oklch
        let hue: JSONValue = color.hue.map(JSONValue.number) ?? .string("none")
        return .object([
            "colorSpace": .string(ColorSpace.oklch.rawValue), "components": .array([.number(color.lightness), .number(color.chroma), hue]), "alpha": .number(color.alpha),
            "hex": .string(withAlpha(1).formatted(.hex))
        ])
    }
}

extension ResolvedPalette {
    func named(_ tokens: [ColorToken]) -> [(name: String, color: PerceptualColor)] {
        let roles = SolvedColorScheme.Role.allCases.map { role in (name: role.rawValue, color: self[role]) }
        let declared = tokens.map { token in (name: token.name, color: self[token]) }
        let names = Set(tokens.map(\.name))
        let stored = tokenOverrides.keys.sorted().compactMap { name in names.contains(name) ? nil : tokenOverrides[name].map { color in (name: name, color: color) } }
        return [roles, declared, stored].flatMap(\.self)
    }
}

extension ThemeDocument {
    public init(_ tokens: DesignTokens, name: String, identifier: String = DesignTokens.identifier) throws(CodingError) {
        let own = tokens.extensions[identifier]
        let edited = tokens.tokens.keys.sorted().compactMap { path -> (appearance: Appearance, name: String, role: SolvedColorScheme.Role?, color: PerceptualColor)? in
            let names: [String] = path.split(separator: ".").lazy.filter { $0 != DesignTokens.Key.root.rawValue }.map(String.init)
            let layer = names.indices.firstNonNil { index in Appearance(rawValue: names[index]).map { (appearance: $0, name: names[(index + 1)...].joined(separator: ".")) } }
            let stated = layer?.name ?? names.last
            let role = stated.flatMap(SolvedColorScheme.Role.init(rawValue:))
            switch layer {
            case nil where role == nil || names.dropLast().contains(where: { SolvedColorScheme.Role(rawValue: $0) != nil }): return nil
            default: break
            }
            let color = tokens[path].flatMap { token in PerceptualColor(token: token.value) }
            let exported = own?["exported"]?[names.joined(separator: ".")].flatMap(PerceptualColor.init(token:))
            return switch (stated, color, exported) {
            case (_, let color?, let exported?) where exported.alpha == color.alpha && exported.deltaE(to: color) <= 1e-6: nil
            case (let stated?, let color?, _) where !stated.isEmpty: (layer?.appearance ?? .all, stated, role, color)
            default: nil
            }
        }
        switch (own?["document"], edited.isEmpty) {
        case (let document?, _): self = try document.decoded()
        case (nil, false): self.init(name: name)
        case (nil, true): throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "No color token is named for a role or an appearance of a theme")))
        }
        func applying<Key: Hashable>(_ changes: [(Appearance, Key, PerceptualColor)], to base: [Appearance: [Key: PerceptualColor]]) -> [Appearance: [Key: PerceptualColor]] {
            let layers = Dictionary(grouping: changes, by: \.0).mapValues { values in Dictionary(values.map { ($0.1, $0.2) }) { _, last in last } }
            return base.merging(layers) { held, layer in held.merging(layer) { _, edited in edited } }
        }
        self.colors = applying(edited.compactMap { entry in entry.role.map { (entry.appearance, $0, entry.color) } }, to: self.colors)
        self.tokens = applying(edited.compactMap { entry in entry.role == nil ? (entry.appearance, entry.name, entry.color) : nil }, to: self.tokens)
    }
}

extension ThemeDocument.Resolved {
    public func designTokens(over inherited: Theme = .default, tokens: [ColorToken] = [], identifier: String = DesignTokens.identifier) throws(InterfaceError) -> DesignTokens {
        let written = applying(to: inherited).colors.variants().flatMap { appearance, palette in palette.named(tokens).map { name, color in ("\(appearance.rawValue).\(name)", color.token) } }
        let exported = Dictionary(written) { first, _ in first }
        let document = try InterfaceError.catching(JSONValue(encoding: source)) { failure in .encoding(source.id, failure) }
        return DesignTokens(
            tokens: exported.mapValues { value in DesignTokens.Token(type: "color", value: value) }, extensions: [identifier: .object(["document": document, "exported": .object(exported)])])
    }
}
