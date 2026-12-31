internal import Algorithms
internal import CasePathsCore
internal import Color
public import Encoding
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DesignTokens: Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Token: Hashable, Sendable {
        public var type: String? = nil
        public var value: JSONValue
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

    public var tokens: [String: Token] = [:]
    public var extensions: [String: JSONValue] = [:]
    @Init(.ignore) fileprivate var refusedGroups: [String] = []

    public static var identifier: String { Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName }

    public subscript(path: String) -> Token? {
        var references = TokenReferences(tokens: tokens)
        return references.token(at: path)
    }

    // --- [DECODING]

    public init(from decoder: any Decoder) throws(any Error) {
        let root = try JSONValue(from: decoder)
        var groups = try GroupExpansion(root, at: decoder.codingPath)
        let expanded = groups.expanded()
        try DecodingError.require(groups.remaining >= 0, .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Groups extend each other into more than \(Self.maximumGroups)")))
        self.init(tokens: Dictionary(uniqueKeysWithValues: Self.leaves(of: expanded, at: [], type: nil)), extensions: root[.extensions]?.object ?? [:])
        refusedGroups = groups.refused.map { path in path.joined(separator: ".") }
    }

    private static func leaves(of node: JSONValue, at path: [String], type inherited: String?) -> [(String, Token)] {
        let type = node[.type]?.string
        switch node[.value] ?? node[.reference].map({ .object([Key.reference.rawValue: $0]) }) {
        case let value?: return [(path.joined(separator: "."), Token(type: type ?? (TokenReference(value) == nil ? inherited : nil), value: value))]
        case nil: return node.groupMembers.flatMap { name, child in leaves(of: child, at: path + [name], type: type ?? inherited) }
        }
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws(any Error) {
        let prefixes = Set(tokens.keys.lazy.flatMap { path in path.indices.lazy.filter { path[$0] == "." }.map { path[..<$0] } })
        let members = tokens.map { path, token in
            let value = token.value.mappingReferences { reference, original in
                let target = reference.path
                return tokens[target] != nil && prefixes.contains(target[...]) ? reference.rooted(original) : original
            }
            return (path: path.split(separator: ".", omittingEmptySubsequences: false)[...], token: Token(type: token.type, value: value ?? token.value))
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

private struct TokenReference {
    let path: String
    let members: ArraySlice<String>

    init?(_ value: JSONValue) {
        switch (value.string, value[.reference]?.string) {
        case (let alias?, _) where alias.hasPrefix("{") && alias.hasSuffix("}"): (path, members) = (String(alias.dropFirst().dropLast()), [])
        case (_, let pointer?) where pointer.hasPrefix("#/") && !pointer.contains(/~(?:[^01]|$)/):
            let names = pointer.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false).map { name in String(name).replacing("~1", with: "/").replacing("~0", with: "~") }
            let owner = names.prefix { name in name != DesignTokens.Key.value.rawValue }
            (path, members) = (owner.joined(separator: "."), names.dropFirst(owner.count + 1))
        case (_, _): return nil
        }
    }

    func rooted(_ original: JSONValue) -> JSONValue {
        switch original[.reference]?.string {
        case let pointer?:
            var parts = pointer.split(separator: "/", omittingEmptySubsequences: false)
            parts.insert(DesignTokens.Key.root.rawValue[...], at: parts.firstIndex(of: DesignTokens.Key.value.rawValue[...]) ?? parts.endIndex)
            var fields = original.object ?? [:]
            fields[DesignTokens.Key.reference.rawValue] = .string(parts.joined(separator: "/"))
            return .object(fields)
        case nil: return .string("{\(path).\(DesignTokens.Key.root.rawValue)}")
        }
    }
}

private struct TokenReferences {
    let tokens: [String: DesignTokens.Token]
    private var settled: [String: DesignTokens.Token?] = [:]
    private(set) var circles: OrderedSet<String> = []

    init(tokens: [String: DesignTokens.Token]) { self.tokens = tokens }

    mutating func token(at path: String) -> DesignTokens.Token? {
        var active: OrderedDictionary<String, ArraySlice<TokenReference>> = [:]
        active[path] = settled[path] == nil ? tokens[path]?.value.references[...] : nil
        while let current = active.keys.last {
            switch active[current]?.popFirst()?.path {
            case let dependency? where active.keys.contains(dependency): circles.formUnion(active.keys.drop { $0 != dependency })
            case let dependency? where settled[dependency] == nil: active[dependency] = tokens[dependency]?.value.references[...]
            case .some: ()
            case nil:
                settled[current] = .some(circles.contains(current) ? nil : tokens[current].flatMap(substituted))
                active.removeLast()
            }
        }
        return settled[path].flatMap(\.self)
    }

    private func substituted(_ token: DesignTokens.Token) -> DesignTokens.Token? {
        let reference = TokenReference(token.value)
        let inherited = reference.flatMap { reference in reference.members.isEmpty ? settled[reference.path].flatMap(\.self)?.type : nil }
        let resolved = token.value.mappingReferences { reference, _ in reference.members.reduce(settled[reference.path].flatMap(\.self)?.value) { node, name in node?.member(name) } }
        return resolved.map { value in DesignTokens.Token(type: token.type ?? inherited, value: value) }
    }
}

private struct GroupExpansion {
    private let root: JSONValue
    private let targets: OrderedDictionary<[String], [String]>
    private var settled: [[String]: JSONValue] = [:]
    private(set) var refused: OrderedSet<[String]> = []
    private(set) var remaining = DesignTokens.maximumGroups

    init(_ root: JSONValue, at codingPath: [any CodingKey]) throws(any Error) {
        let groups = sequence(state: [(path: [String](), node: root)]) { pending -> (path: [String], node: JSONValue)? in
            pending.popLast().map { group in
                pending.append(contentsOf: group.node.groupMembers.sorted { first, second in first.key > second.key }.map { name, child in (group.path + [name], child) })
                return group
            }
        }
        self.root = root
        targets = try OrderedDictionary(
            uniqueKeysWithValues: groups.compactMap { path, node in
                try DecodingError.require(
                    path.last?.contains(".") != true, .dataCorrupted(.init(codingPath: codingPath + path.map(StringCodingKey.init(stringValue:)), debugDescription: "A token name holds a dot")))
                return node[.extends].map { stated in
                    let pointer = stated.string?.hasPrefix("#/") == true ? JSONValue.object([DesignTokens.Key.reference.rawValue: stated]) : stated
                    let target = TokenReference(pointer).flatMap { reference in reference.members.isEmpty ? reference.path : nil }
                    return (path, target?.split(separator: ".", omittingEmptySubsequences: false).map(String.init) ?? [])
                }
            })
    }

    mutating func expanded() -> JSONValue {
        targets.keys.forEach { path in settle(path) }
        return copied(root, at: [])
    }

    private func group(at path: [String]) -> JSONValue? {
        let node: JSONValue? = path.reduce(root) { (node: JSONValue?, name: String) in node?.object?[name] }
        return node.flatMap { $0.group == nil ? nil : $0 }
    }

    private mutating func settle(_ path: [String]) {
        var active: OrderedSet<[String]> = settled[path] == nil ? [path] : []
        while let current = active.last {
            let target: [String]? = targets[current].flatMap { target in current.starts(with: target) || group(at: target) == nil ? nil : target }
            let waiting = dependency(under: current, of: current) ?? target.flatMap { dependency(under: $0, of: current) }
            switch waiting {
            case let dependency? where active.contains(dependency): refused.formUnion(active.drop { $0 != dependency })
            case let dependency?: active.append(dependency)
            case nil:
                refused.formUnion(target == nil ? [current] : [])
                let base: JSONValue = target.map { path in copied(group(at: path) ?? .object([:]), at: path) } ?? .object([:])
                let own = members(of: group(at: current) ?? .object([:]), at: current)
                settled[current] = merged(own, over: base)
                active.removeLast()
            }
        }
    }

    private func dependency(under path: [String], of current: [String]) -> [String]? {
        let start = targets.keys.partitioningIndex { !$0.lexicographicallyPrecedes(path) }
        return targets.keys[start...].lazy.prefix { $0.starts(with: path) }.first { $0 != current && settled[$0] == nil && !refused.contains($0) }
    }

    private mutating func copied(_ node: JSONValue, at path: [String]) -> JSONValue { settled[path].map { count($0) } ?? members(of: node, at: path) }

    private mutating func members(of node: JSONValue, at path: [String]) -> JSONValue {
        remaining -= 1
        switch node.group {
        case var fields? where remaining >= 0:
            fields[DesignTokens.Key.extends.rawValue] = nil
            return .object(fields.mapKeyedValues { name, child in Self.isMember(name) ? copied(child, at: path + [name]) : child })
        default: return node
        }
    }

    static func isMember(_ name: String) -> Bool { !name.hasPrefix("$") || name == DesignTokens.Key.root.rawValue }

    private mutating func count(_ node: JSONValue) -> JSONValue {
        let nodes = sequence(state: [node]) { pending -> JSONValue? in
            pending.popLast().map { node in
                pending.append(contentsOf: node.groupMembers.values)
                return node
            }
        }
        remaining -= nodes.prefix(max(0, remaining) + 1).reduce(0) { count, _ in count + 1 }
        return node
    }

    private func merged(_ own: JSONValue, over base: JSONValue) -> JSONValue {
        switch (own.group, base.group) {
        case (let fields?, let held?): .object(held.merging(fields) { held, own in merged(own, over: held) })
        case (_, _): own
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

extension JSONValue {
    fileprivate var group: [String: JSONValue]? {
        switch self {
        case .object(let fields) where fields[DesignTokens.Key.value.rawValue] == nil && fields[DesignTokens.Key.reference.rawValue] == nil: return fields
        default: return nil
        }
    }

    fileprivate var groupMembers: [String: Self] { group?.filter { name, _ in GroupExpansion.isMember(name) } ?? [:] }

    fileprivate func mappingReferences(_ transform: (TokenReference, Self) -> Self?) -> Self? {
        switch (TokenReference(self), self) {
        case (let reference?, _): return transform(reference, self)
        case (nil, .array(let items)):
            let resolved = items.compactMap { $0.mappingReferences(transform) }
            return resolved.count == items.count ? .array(resolved) : nil
        case (nil, .object) where self[.reference] != nil: return nil
        case (nil, .object(let fields)):
            let resolved = fields.compactMapValues { $0.mappingReferences(transform) }
            return resolved.count == fields.count ? .object(resolved) : nil
        case (nil, _): return self
        }
    }

    fileprivate var references: [TokenReference] {
        switch (TokenReference(self), self) {
        case (let reference?, _): [reference]
        case (nil, .array(let items)): items.flatMap(\.references)
        case (nil, .object(let fields)): fields.sorted { first, second in first.key < second.key }.flatMap(\.value.references)
        case (nil, _): []
        }
    }

    fileprivate subscript(key: DesignTokens.Key) -> Self? { self[key.rawValue] }

    fileprivate func member(_ name: String) -> Self? {
        switch self {
        case .object(let members): members[name]
        case .array(let items): Int(name).flatMap { index in String(index) == name && items.indices.contains(index) ? items[index] : nil }
        case _: nil
        }
    }
}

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
        let paths = tokens.tokens.keys.sorted()
        var references = TokenReferences(tokens: tokens.tokens)
        let values = Dictionary(uniqueKeysWithValues: paths.map { path in (path, references.token(at: path)?.value) })
        try Self.refuse(tokens.refusedGroups + references.circles, "Tokens or groups refer to each other, or to nothing: ")
        let requested = paths.compactMap { path -> (path: String, names: [String], appearance: Appearance, name: String, role: SolvedColorScheme.Role?)? in
            let names: [String] = path.split(separator: ".").lazy.filter { $0 != DesignTokens.Key.root.rawValue }.map(String.init)
            let layer = names.indices.firstNonNil { index in Appearance(rawValue: names[index]).map { (appearance: $0, name: names[(index + 1)...].joined(separator: ".")) } }
            let stated = layer?.name ?? names.last
            let role = stated.flatMap(SolvedColorScheme.Role.init(rawValue:))
            let isNamed = layer != nil || role != nil && !names.dropLast().contains { SolvedColorScheme.Role(rawValue: $0) != nil }
            return stated.flatMap { stated in isNamed && !stated.isEmpty ? (path, names, layer?.appearance ?? .all, stated, role) : nil }
        }
        try Self.refuse(requested.map(\.path).filter { path in values[path].flatMap(\.self) == nil }, "A color refers to a token that is not there: ")
        let edited = requested.compactMap { entry -> (appearance: Appearance, name: String, role: SolvedColorScheme.Role?, color: PerceptualColor)? in
            let path = entry.names.joined(separator: ".")
            let exported = own?["exported"]?[path].flatMap(PerceptualColor.init(token:))
            let headroom = own?["headroom"]?[path]?.double
            return values[entry.path].flatMap(\.self).flatMap(PerceptualColor.init(token:)).flatMap { color in
                exported.map { $0.alpha == color.alpha && $0.deltaE(to: color) <= 1e-6 } == true
                    ? nil : (entry.appearance, entry.name, entry.role, PerceptualColor(xyz: color.xyz, alpha: color.alpha, headroom: headroom))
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

    private static func refuse(_ paths: [String], _ reason: String) throws(CodingError) {
        switch paths.first {
        case let first?:
            let keys = first.split(separator: ".").map { StringCodingKey(stringValue: String($0)) }
            throw .decoding(.dataCorrupted(.init(codingPath: keys, debugDescription: reason + paths.uniqued().joined(separator: ", "))))
        case nil: ()
        }
    }
}

extension ThemeDocument.Resolved {
    public func designTokens(over inherited: Theme = .default, tokens: [ColorToken] = [], identifier: String = DesignTokens.identifier) throws(InterfaceError) -> DesignTokens {
        let written = applying(to: inherited).colors.variants().flatMap { appearance, palette in palette.named(tokens).map { name, color in ("\(appearance.rawValue).\(name)", color) } }
        let colors = Dictionary(written) { first, _ in first }
        let exported = colors.mapValues(\.token)
        let headroom = colors.compactMapValues { $0.headroom.map(JSONValue.number) }
        let document = try InterfaceError.catching(JSONValue(encoding: source)) { failure in .encoding(source.id, failure) }
        return DesignTokens(
            tokens: exported.mapValues { value in DesignTokens.Token(type: "color", value: value) },
            extensions: [identifier: .object(["document": document, "exported": .object(exported), "headroom": .object(headroom)])])
    }
}
