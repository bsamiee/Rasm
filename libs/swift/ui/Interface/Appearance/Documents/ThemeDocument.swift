internal import Algorithms
public import Color
public import CoreTransferable
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
public import SwiftUI
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ThemeDocument: Codable, Equatable, Identifiable, Sendable {
    public enum Appearance: String, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case all
        case light
        case dark
        case lightIncreasedContrast
        case darkIncreasedContrast

        public static let resolvedCases: [Self] = [.light, .dark, .lightIncreasedContrast, .darkIncreasedContrast]

        init(scheme: ColorScheme, contrast: ColorSchemeContrast) {
            self =
                switch (scheme, contrast) {
                case (.light, .increased): .lightIncreasedContrast
                case (.dark, .increased): .darkIncreasedContrast
                case (.dark, _): .dark
                default: .light
                }
        }

        var traits: (scheme: ColorScheme, contrast: ColorSchemeContrast)? {
            switch self {
            case .all: nil
            case .light: (.light, .standard)
            case .dark: (.dark, .standard)
            case .lightIncreasedContrast: (.light, .increased)
            case .darkIncreasedContrast: (.dark, .increased)
            }
        }

        fileprivate var mediaQuery: String? {
            switch self {
            case .all, .light: nil
            case .dark: "(prefers-color-scheme: dark)"
            case .lightIncreasedContrast: "(prefers-color-scheme: light) and (prefers-contrast: more)"
            case .darkIncreasedContrast: "(prefers-color-scheme: dark) and (prefers-contrast: more)"
            }
        }

        public var layers: [Self] {
            switch self {
            case .all: [.all]
            case .light, .dark: [.all, self]
            case .lightIncreasedContrast: [.all, .light, self]
            case .darkIncreasedContrast: [.all, .dark, self]
            }
        }
    }

    public enum Seed: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case light
        case dark
        case accent
        case success
        case warning
        case destructive
        case info

        var path: WritableKeyPath<SolvedColorScheme.Seeds, PerceptualColor> {
            switch self {
            case .light: \.light
            case .dark: \.dark
            case .accent: \.accent
            case .success: \.success
            case .warning: \.warning
            case .destructive: \.destructive
            case .info: \.info
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case name
        case parent
        case colors
        case tokens
        case seeds
        case variant
        case metrics
        case typography
    }

    private enum Ancestor {
        case document(ThemeDocument)
        case resolved(Result<Resolved, InterfaceError>)
    }

    public struct Resolved: Sendable {
        public let source: ThemeDocument
        public let document: ThemeDocument
        public let solvedPalette: Palette?

        public func applying(to inherited: Theme) -> Theme {
            var palette = solvedPalette ?? inherited.colors
            palette.chartOverride = inherited.colors.chartOverride
            palette.systemColors = inherited.colors.systemColors
            palette.scopedAccent = inherited.colors.scopedAccent
            palette.overrides = inherited.colors.overrides.merging(palette.overrides) { _, solved in solved }
            let roleOverrides = Dictionary(
                uniqueKeysWithValues: Set(document.colors.values.flatMap(\.keys)).map { role in
                    let layers = document.colors.compactMapValues { colors in colors[role] }
                    return (role, AdaptiveColor(overrides: layers, fallback: palette.unresolved(role)))
                })
            palette.overrides.merge(roleOverrides) { _, child in child }
            let tokenOverrides = Dictionary(
                uniqueKeysWithValues: Set(document.tokens.values.flatMap(\.keys)).map { name in (name, document.tokens.compactMapValues { colors in colors[name].map(AdaptiveColor.init(uniform:)) }) })
            palette.tokenOverrides = inherited.colors.tokenOverrides.merging(tokenOverrides) { held, own in held.merging(own) { _, child in child } }
            var theme = inherited
            theme.colors = palette
            theme.typography = document.typography?.merging(over: inherited.typography) ?? inherited.typography
            switch document.metrics {
            case let metrics?: theme.apply(metrics)
            case nil: break
            }
            return theme
        }
    }

    public static let currentVersion = 1
    public static let maximumDocumentBytes = 1 << 20

    public var name: String
    public var id: UUID = UUID()
    public var parent: UUID? = nil
    public var colors: [Appearance: [SolvedColorScheme.Role: PerceptualColor]] = [:]
    public var tokens: [Appearance: [String: PerceptualColor]] = [:]
    public var seeds: [Seed: PerceptualColor] = [:]
    public var variant: SolvedColorScheme.Variant? = nil
    public var metrics: MetricsOverride? = nil
    public var typography: Typography? = nil

    public func duplicate(name: String) -> Self { Self(name: name, parent: parent, colors: colors, tokens: tokens, seeds: seeds, variant: variant, metrics: metrics, typography: typography) }

    private static func channels(_ color: PerceptualColor) -> SIMD4<Float> {
        let linear = color.linear(.sRGB)
        return SIMD4(Float(linear.x), Float(linear.y), Float(linear.z), Float(color.alpha))
    }

    private static func color(_ channels: SIMD4<Float>) -> PerceptualColor {
        PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(channels.x), Double(channels.y), Double(channels.z)), alpha: Double(channels.w))
    }

    private static func flattened<Name: Hashable>(_ layers: [Appearance: [Name: PerceptualColor]], over inherited: [Appearance: [Name: PerceptualColor]]?) -> [Appearance: [Name: PerceptualColor]] {
        Dictionary(
            uniqueKeysWithValues: Appearance.resolvedCases.map { appearance in
                let base = inherited?[appearance] ?? [:]
                return (appearance, appearance.layers.compactMap { layer in layers[layer] }.reduce(base) { result, overrides in result.merging(overrides) { _, child in child } })
            })
    }

    private static func invalidField(name: String, colors: some Sequence<SIMD4<Float>>) -> (key: CodingKeys, description: String)? {
        let invalidName = name.allSatisfy(\.isWhitespace) ? (CodingKeys.name, "Empty theme name") : nil
        let invalidColor = colors.first { channels in !channels.x.isFinite || !channels.y.isFinite || !channels.z.isFinite || !(0...1).contains(channels.w) }
        return invalidName ?? invalidColor.map { _ in (.colors, "Invalid linear color components") }
    }

    // --- [CODING]

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .schemaVersion)
        switch version {
        case Self.currentVersion: break
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: fields.codingPath + [CodingKeys.schemaVersion], debugDescription: "Unsupported theme schema version \(version)",
                    underlyingError: InterfaceError.unsupportedVersion(version)))
        }
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let id = try fields.decode(UUID.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        let linearColors = try fields.decodeIfPresent([Appearance: [SolvedColorScheme.Role: SIMD4<Float>]].self, forKey: .colors) ?? [:]
        let linearTokens = try fields.decodeIfPresent([Appearance: [String: SIMD4<Float>]].self, forKey: .tokens) ?? [:]
        switch Self.invalidField(name: name, colors: chain(linearColors.values.flatMap(\.values), linearTokens.values.flatMap(\.values))) {
        case let invalid?: throw DecodingError.dataCorruptedError(forKey: invalid.key, in: fields, debugDescription: invalid.description)
        case nil: break
        }
        self = Self(
            name: name, id: id, parent: try fields.decodeIfPresent(UUID.self, forKey: .parent), colors: linearColors.mapValues { layer in layer.mapValues(Self.color) },
            tokens: linearTokens.mapValues { layer in layer.mapValues(Self.color) }, seeds: try fields.decodeIfPresent([Seed: PerceptualColor].self, forKey: .seeds) ?? [:],
            variant: try fields.decodeIfPresent(SolvedColorScheme.Variant.self, forKey: .variant), metrics: try fields.decodeIfPresent(MetricsOverride.self, forKey: .metrics),
            typography: try fields.decodeIfPresent(Typography.self, forKey: .typography))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let linearColors: [Appearance: [SolvedColorScheme.Role: SIMD4<Float>]] = colors.mapValues { layer in layer.mapValues(Self.channels) }
        let linearTokens: [Appearance: [String: SIMD4<Float>]] = tokens.mapValues { layer in layer.mapValues(Self.channels) }
        switch Self.invalidField(name: name, colors: chain(linearColors.values.flatMap(\.values), linearTokens.values.flatMap(\.values))) {
        case let invalid?: throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath + [invalid.key], debugDescription: invalid.description))
        case nil: break
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Self.currentVersion, forKey: .schemaVersion)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(parent, forKey: .parent)
        try fields.encode(linearColors, forKey: .colors)
        try fields.encodeIfPresent(linearTokens.isEmpty ? nil : linearTokens, forKey: .tokens)
        try fields.encodeIfPresent(seeds.isEmpty ? nil : seeds, forKey: .seeds)
        try fields.encodeIfPresent(variant, forKey: .variant)
        try fields.encodeIfPresent(metrics, forKey: .metrics)
        try fields.encodeIfPresent(typography, forKey: .typography)
    }

    public func encoded() throws(InterfaceError) -> Data {
        let data = try InterfaceError.catching(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(self)) { failure in .encoding(id, failure) }
        return switch data.count {
        case ...Self.maximumDocumentBytes: data
        default: throw InterfaceError.oversizedDocument(id, bytes: data.count)
        }
    }

    // --- [FILES]

    public init(contentsOf file: URL, identifier: String = DesignTokens.identifier) throws(InterfaceError) {
        let data = try Self.data(at: file)
        switch try InterfaceError.decoded(JSONValue.self, from: data, at: file)[CodingKeys.schemaVersion.rawValue] {
        case .some: self = try Self(data, from: file)
        case nil:
            let tokens = try InterfaceError.decoded(DesignTokens.self, from: data, at: file)
            let name = file.lastPathComponent.split(separator: ".").first.map { name in String(name) }
            self = try InterfaceError.catching(Self(tokens, name: name ?? file.lastPathComponent, identifier: identifier)) { failure in .decoding(file, failure) }
        }
    }

    init(_ data: Data, from file: URL) throws(InterfaceError) { self = try InterfaceError.decoded(Self.self, from: data, at: file) }

    static func data(at file: URL) throws(InterfaceError) -> Data {
        let status = try InterfaceError.filing(file) { try file.filePath.stat() }
        return switch (status.type, status.size) {
        case (.regular, ...Int64(maximumDocumentBytes)): try InterfaceError.filing(file) { try Data(contentsOf: file) }
        case (.regular, let bytes): throw .oversizedFile(file, bytes: bytes)
        default: throw .notRegularFile(file)
        }
    }

    // --- [RESOLUTION]

    public func resolve(lookingUp lookup: (UUID) -> Self?) throws(InterfaceError) -> Resolved {
        var memo: [UUID: Result<Resolved, InterfaceError>] = [:]
        return try resolve(lookingUp: lookup, memo: &memo).get()
    }

    package func resolve(lookingUp lookup: (UUID) -> Self?, memo: inout [UUID: Result<Resolved, InterfaceError>]) -> Result<Resolved, InterfaceError> {
        memo[id]
            ?? {
                let ancestors = withoutActuallyEscaping(lookup) { lookup in
                    let known = memo
                    let initial = (next: Optional(Ancestor.document(self)), visited: Set([id]))
                    return Array(
                        sequence(state: initial) { state -> Ancestor? in
                            let current = state.next
                            switch current {
                            case .document(let child):
                                state.next = child.parent.map { parent in
                                    state.visited.insert(parent).inserted
                                        ? known[parent].map(Ancestor.resolved) ?? lookup(parent).flatMap { candidate in candidate.id == parent ? .document(candidate) : nil }
                                            ?? .resolved(.failure(.missingParent(document: child.id, parent: parent))) : .resolved(.failure(.inheritanceCycle(document: child.id, ancestor: parent)))
                                }
                            case .resolved, nil: state.next = nil
                            }
                            return current
                        })
                }
                let inherited: Result<Resolved?, InterfaceError> = ancestors.dropFirst().reversed().reduce(.success(nil)) { resolved, ancestor in
                    switch ancestor {
                    case .resolved(let result): result.map(Optional.some)
                    case .document(let document):
                        resolved.flatMap { parent in
                            let result = document.resolving(over: parent)
                            memo[document.id] = result
                            return result.map(Optional.some)
                        }
                    }
                }
                let result = inherited.flatMap { resolving(over: $0) }
                memo[id] = result
                return result
            }()
    }

    private func resolving(over inherited: Resolved?) -> Result<Resolved, InterfaceError> {
        let channels = chain(colors.values.flatMap(\.values), tokens.values.flatMap(\.values)).map(Self.channels)
        return Self.invalidField(name: name, colors: channels).map { invalid in Result.failure(invalid.key == .name ? .invalidName(id) : .invalidColor(id)) } ?? merging(over: inherited)
    }

    private func merging(over inherited: Resolved?) -> Result<Resolved, InterfaceError> {
        let mergedSeeds = (inherited?.document.seeds ?? [:]).merging(seeds) { _, own in own }
        let mergedVariant = variant ?? inherited?.document.variant
        let mergedMetrics = metrics?.merging(over: inherited?.document.metrics) ?? inherited?.document.metrics
        let mergedTypography = typography?.merging(over: inherited?.document.typography) ?? inherited?.document.typography
        let solvedPalette: Result<Palette?, ColorError> =
            switch (seeds.isEmpty, variant) {
            case (true, nil): .success(inherited?.solvedPalette)
            default:
                Result { () throws(ColorError) in
                    let solving = mergedSeeds.reduce(into: SolvedColorScheme.default.configuration.seeds) { seeds, entry in seeds[keyPath: entry.key.path] = entry.value }
                    return try Palette(seeds: solving, variant: mergedVariant ?? .fidelity)
                }
            }
        let resolvedDocument = Self(
            name: name, id: id, colors: Self.flattened(colors, over: inherited?.document.colors), tokens: Self.flattened(tokens, over: inherited?.document.tokens), seeds: mergedSeeds,
            variant: mergedVariant, metrics: mergedMetrics, typography: mergedTypography)

        return solvedPalette.map { Resolved(source: self, document: resolvedDocument, solvedPalette: $0) }.mapError { InterfaceError.colorScheme(id, $0) }
    }
}

extension ThemeDocument.Resolved {
    public func css(over inherited: Theme = .default, tokens: [ColorToken] = [], selector: String = ":root", property: (String) -> String = { name in "--\(name.replacing(".", with: "-"))" }) -> String
    {
        let palette = applying(to: inherited).colors
        let rules = ThemeDocument.Appearance.resolvedCases.compactMap { appearance in
            appearance.traits.map { traits in
                let colors = palette.resolved(for: traits.scheme, contrast: traits.contrast).named(tokens)
                let declarations = colors.map { name, color in "  \(property(name)): \(color.css);" }.joined(separator: "\n")
                let rule = "\(selector) {\n\(declarations)\n}"
                return appearance.mediaQuery.map { query in "@media \(query) {\n\(rule)\n}" } ?? rule
            }
        }
        return rules.joined(separator: "\n\n") + "\n"
    }
}

extension ThemeDocument.Resolved: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { resolved in try resolved.document.encoded() }.suggestedFileName { resolved in resolved.document.name }
        DataRepresentation(exportedContentType: DesignTokens.contentType) { resolved in
            try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(resolved.designTokens())
        }.suggestedFileName { resolved in resolved.document.name }
        DataRepresentation(exportedContentType: .css) { resolved in Data(resolved.css().utf8) }.suggestedFileName { resolved in resolved.document.name }
    }
}

struct ThemeDocumentModifier: ViewModifier {
    @Environment(\.configuredTheme) private var inherited
    @Environment(\.systemColors) private var systemColors

    let document: ThemeDocument.Resolved?

    func body(content: Content) -> some View {
        var base = inherited
        base.colors.systemColors = systemColors
        return content.environment(\.theme, document?.applying(to: base) ?? base)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func themeDocument(_ document: ThemeDocument.Resolved) -> some View { modifier(ThemeDocumentModifier(document: document)) } }
