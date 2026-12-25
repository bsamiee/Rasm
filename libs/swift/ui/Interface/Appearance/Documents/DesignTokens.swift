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
        let chain = Array(sequence(first: path) { step in tokens[step]?.target }.prefix(tokens.count + 1))
        return chain.last.flatMap { end in tokens[end] }.flatMap { end in end.target == nil ? Token(type: chain.lazy.compactMap { step in tokens[step]?.type }.first, value: end.value) : nil }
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
            let extended = path.flatMap { path in path.split(separator: ".").reduce(Optional(root)) { group, name in group?[String(name)] } }
            let base = extended.map { group in expanded(group, in: root, through: seen.union([path].compactMap(\.self)), remaining: &remaining) }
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
        let groups = Self.groups(tokens.map { path, token in (path: path.split(separator: ".").map { name in String(name) }[...], token: token) })
        let extensions: [String: JSONValue] = extensions.isEmpty ? [:] : [Key.extensions.rawValue: .object(extensions)]
        try groups.merging(extensions) { _, own in own }.encode(to: encoder)
    }

    private static func groups(_ members: [(path: ArraySlice<String>, token: Token)]) -> [String: JSONValue] {
        Dictionary(grouping: members) { member in member.path.first ?? Key.root.rawValue }.mapValues { members in
            switch members.first {
            case let only? where members.count == 1 && only.path.count <= 1:
                let type: [String: JSONValue] = only.token.type.map { type in [Key.type.rawValue: .string(type)] } ?? [:]
                return .object(type.merging([Key.value.rawValue: only.token.value]) { _, value in value })
            default: return .object(groups(members.map { member in (path: member.path.dropFirst(), token: member.token) }))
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

    func color(_ components: SIMD3<Double>, alpha: Double) -> PerceptualColor {
        switch self {
        case .srgb: PerceptualColor(gamut: .sRGB, encoded: components, alpha: alpha)
        case .linear: PerceptualColor(gamut: .sRGB, linear: components, alpha: alpha)
        case .displayP3: PerceptualColor(gamut: .displayP3, encoded: components, alpha: alpha)
        case .a98: PerceptualColor(gamut: .a98RGB, encoded: components, alpha: alpha)
        case .proPhoto: PerceptualColor(gamut: .proPhoto, encoded: components, alpha: alpha)
        case .rec2020: PerceptualColor(gamut: .rec2020, encoded: components, alpha: alpha)
        case .oklab: PerceptualColor(oklab: components, alpha: alpha)
        case .oklch: PerceptualColor(oklch: PerceptualColor.OKLCH(lightness: components.x, chroma: components.y, hue: components.z, alpha: alpha))
        case .xyz: PerceptualColor(xyz: components, alpha: alpha)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue { fileprivate subscript(key: DesignTokens.Key) -> Self? { self[key.rawValue] } }

extension PerceptualColor {
    fileprivate init?(token: JSONValue) {
        let components = (token["components"]?.array ?? []).map { component in component.double ?? 0 }
        let space = components.count == 3 ? token["colorSpace"]?.string.flatMap(ColorSpace.init(rawValue:)) : nil
        let stated = space.map { space in space.color(SIMD3(components[0], components[1], components[2]), alpha: token["alpha"]?.double ?? 1) }
        switch stated ?? (token["hex"] ?? token).string.flatMap({ hex in Self(hex: hex) }) {
        case let color?: self = color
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
        let edited = tokens.tokens.keys.sorted().compactMap { path -> (appearance: Appearance, name: String, color: PerceptualColor)? in
            let names = path.split(separator: ".").map { name in String(name) }.filter { name in name != DesignTokens.Key.root.rawValue }
            let start = names.firstIndex { name in Appearance(rawValue: name) != nil }
            let stated: String? =
                switch start {
                case let start?: names[(start + 1)...].joined(separator: ".")
                case nil: names.dropLast().contains { name in SolvedColorScheme.Role(rawValue: name) != nil } ? nil : names.last.flatMap(SolvedColorScheme.Role.init(rawValue:))?.rawValue
                }
            let color = tokens[path].flatMap { token in PerceptualColor(token: token.value) }
            let exported = own?["exported"]?[path].flatMap(PerceptualColor.init(token:))
            let isChanged = color.map { color in exported.map { exported in exported.alpha != color.alpha || exported.deltaE(to: color) > 1e-6 } ?? true } ?? false
            return switch (stated, color) {
            case (let stated?, let color?) where isChanged && !stated.isEmpty: (appearance: start.flatMap { start in Appearance(rawValue: names[start]) } ?? .all, name: stated, color: color)
            default: nil
            }
        }
        switch (own?["document"], edited.isEmpty) {
        case (let document?, _): self = try document.decoded()
        case (nil, false): self.init(name: name)
        case (nil, true): throw .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: "No color token is named for a role or an appearance of a theme")))
        }
        let roles = edited.compactMap { entry in SolvedColorScheme.Role(rawValue: entry.name).map { role in (appearance: entry.appearance, role: role, color: entry.color) } }
        let named = edited.filter { entry in SolvedColorScheme.Role(rawValue: entry.name) == nil }
        self.colors = roles.reduce(into: self.colors) { layers, entry in layers[entry.appearance, default: [:]][entry.role] = entry.color }
        self.tokens = named.reduce(into: self.tokens) { layers, entry in layers[entry.appearance, default: [:]][entry.name] = entry.color }
    }
}

extension ThemeDocument.Resolved {
    public func designTokens(over inherited: Theme = .default, tokens: [ColorToken] = [], identifier: String = DesignTokens.identifier) throws(InterfaceError) -> DesignTokens {
        let palette = applying(to: inherited).colors
        let written = ThemeDocument.Appearance.resolvedCases.flatMap { appearance -> [(String, JSONValue)] in
            let colors = appearance.traits.map { traits in palette.resolved(for: traits.scheme, contrast: traits.contrast).named(tokens) } ?? []
            return colors.map { name, color in ("\(appearance.rawValue).\(name)", color.token) }
        }
        let exported = Dictionary(written) { first, _ in first }
        let document = try InterfaceError.catching(JSONValue(encoding: source)) { failure in .encoding(source.id, failure) }
        return DesignTokens(
            tokens: exported.mapValues { value in DesignTokens.Token(type: "color", value: value) }, extensions: [identifier: .object(["document": document, "exported": .object(exported)])])
    }
}
