public import Color
public import CoreTransferable
public import Encoding
public import Foundation
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public struct ThemeDocument: Codable, Equatable, Identifiable, Sendable {
    // --- [SCHEMA]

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

        public var layers: [Self] {
            switch self {
            case .all: [.all]
            case .light, .dark: [.all, self]
            case .lightIncreasedContrast: [.all, .light, self]
            case .darkIncreasedContrast: [.all, .dark, self]
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case name
        case parent
        case colors
        case seeds
        case variant
        case metrics
        case typography
    }

    private enum Ancestor {
        case document(ThemeDocument)
        case resolved(Result<Resolved, DomainError<ThemeReason>>)
    }

    public static let currentVersion = 1
    public static let maximumDocumentBytes = 1 << 20

    public let id: UUID
    public var name: String
    public var parent: UUID?
    public var colors: [Appearance: [Palette.Role: PerceptualColor]]
    public var seeds: SchemeSeeds?
    public var variant: SchemeVariant?
    public var metrics: MetricsOverride?
    public var typography: Typography?

    public init(
        name: String, id: UUID = UUID(), parent: UUID? = nil, colors: [Appearance: [Palette.Role: PerceptualColor]] = [:], seeds: SchemeSeeds? = nil, variant: SchemeVariant? = nil,
        metrics: MetricsOverride? = nil, typography: Typography? = nil
    ) {
        self.id = id
        self.name = name
        self.parent = parent
        self.colors = colors
        self.seeds = seeds
        self.variant = variant
        self.metrics = metrics
        self.typography = typography
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .schemaVersion)
        switch version {
        case Self.currentVersion: break
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: fields.codingPath + [CodingKeys.schemaVersion], debugDescription: "Unsupported theme schema version \(version)",
                    underlyingError: DomainError<ThemeReason>(subject: String(version), reason: .unsupportedVersion(version))))
        }
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let id = try fields.decode(UUID.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        let linearColors = try fields.decodeIfPresent([Appearance: [Palette.Role: SIMD4<Float>]].self, forKey: .colors) ?? [:]
        switch Self.invalidField(name: name, colors: linearColors) {
        case let invalid?: throw DecodingError.dataCorruptedError(forKey: invalid.key, in: fields, debugDescription: invalid.description)
        case nil: break
        }
        let decodedColors = linearColors.mapValues { layer in
            layer.mapValues { channels in PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(channels.x), Double(channels.y), Double(channels.z)), alpha: Double(channels.w)) }
        }
        self.init(
            name: name, id: id, parent: try fields.decodeIfPresent(UUID.self, forKey: .parent), colors: decodedColors, seeds: try fields.decodeIfPresent(SchemeSeeds.self, forKey: .seeds),
            variant: try fields.decodeIfPresent(SchemeVariant.self, forKey: .variant), metrics: try fields.decodeIfPresent(MetricsOverride.self, forKey: .metrics),
            typography: try fields.decodeIfPresent(Typography.self, forKey: .typography))
    }

    public func encode(to encoder: any Encoder) throws {
        let linearColors: [Appearance: [Palette.Role: SIMD4<Float>]] = colors.mapValues { layer in layer.mapValues(Self.channels) }
        switch Self.invalidField(name: name, colors: linearColors) {
        case let invalid?: throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath + [invalid.key], debugDescription: invalid.description))
        case nil: break
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Self.currentVersion, forKey: .schemaVersion)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(parent, forKey: .parent)
        try fields.encode(linearColors, forKey: .colors)
        try fields.encodeIfPresent(seeds, forKey: .seeds)
        try fields.encodeIfPresent(variant, forKey: .variant)
        try fields.encodeIfPresent(metrics, forKey: .metrics)
        try fields.encodeIfPresent(typography, forKey: .typography)
    }

    // --- [RESOLUTION]

    public struct Resolved: Sendable {
        public let document: ThemeDocument
        public let solvedPalette: Palette?

        fileprivate init(document: ThemeDocument, solvedPalette: Palette?) {
            self.document = document
            self.solvedPalette = solvedPalette
        }

        public func applying(to inherited: Theme) -> Theme {
            var palette = solvedPalette ?? inherited.colors
            palette.washOverrides = inherited.colors.washOverrides
            palette.chartOverride = inherited.colors.chartOverride
            palette.systemAccent = inherited.colors.systemAccent
            palette.scopedAccent = inherited.colors.scopedAccent
            palette.overrides = inherited.colors.overrides.merging(palette.overrides) { _, solved in solved }
            let roleOverrides = Dictionary(
                uniqueKeysWithValues: Set(document.colors.values.flatMap(\.keys)).map { role in
                    let layers = document.colors.compactMapValues { colors in colors[role] }
                    return (role, AdaptiveColor(overrides: layers, fallback: palette.unresolved(role)))
                })
            palette.overrides.merge(roleOverrides) { _, child in child }
            let baseSpacing = document.metrics?.density?.spacingScale ?? inherited.spacing
            let spacing = baseSpacing.with(item: document.metrics?.itemSpacing, contentPadding: document.metrics?.contentPadding)
            let baseRadii = document.metrics?.density?.cornerRadii ?? inherited.radii
            let radii = baseRadii.with(fixedRadius: document.metrics?.cornerRadius)
            let typography = document.typography?.merging(over: inherited.typography) ?? inherited.typography
            var surface = inherited.surface
            surface.defaultDensity = document.metrics?.density ?? surface.defaultDensity
            surface.usesConcentricCorners = surface.usesConcentricCorners && document.metrics?.cornerRadius == nil
            return Theme(colors: palette, typography: typography, spacing: spacing, radii: radii, elevation: inherited.elevation, motion: inherited.motion, surface: surface)
        }
    }

    public func resolve(lookingUp lookup: (UUID) -> Self?) throws(DomainError<ThemeReason>) -> Resolved {
        var memo: [UUID: Result<Resolved, DomainError<ThemeReason>>] = [:]
        return try resolve(lookingUp: lookup, memo: &memo).get()
    }

    package func resolve(lookingUp lookup: (UUID) -> Self?, memo: inout [UUID: Result<Resolved, DomainError<ThemeReason>>]) -> Result<Resolved, DomainError<ThemeReason>> {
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
                                            ?? .resolved(.failure(.init(document: child.id, reason: .missingParent(document: child.id, parent: parent))))
                                        : .resolved(.failure(.init(document: child.id, reason: .inheritanceCycle(document: child.id, ancestor: parent))))
                                }
                            case .resolved, nil: state.next = nil
                            }
                            return current
                        })
                }
                let inherited: Result<Resolved?, DomainError<ThemeReason>> = ancestors.dropFirst().reversed().reduce(.success(nil)) { resolved, ancestor in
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

    private func resolving(over inherited: Resolved?) -> Result<Resolved, DomainError<ThemeReason>> {
        let channels = colors.mapValues { layer in layer.mapValues(Self.channels) }
        return Self.invalidField(name: name, colors: channels).map { invalid in Result.failure(.init(document: id, reason: invalid.key == .name ? .invalidName(id) : .invalidColor(id))) }
            ?? merging(over: inherited)
    }

    private func merging(over inherited: Resolved?) -> Result<Resolved, DomainError<ThemeReason>> {
        let flattened = Dictionary(
            uniqueKeysWithValues: Appearance.resolvedCases.map { appearance in
                let base = inherited?.document.colors[appearance] ?? [:]
                let merged = appearance.layers.compactMap { layer in colors[layer] }.reduce(base) { result, overrides in result.merging(overrides) { _, child in child } }
                return (appearance, merged)
            })
        let mergedSeeds = seeds ?? inherited?.document.seeds
        let mergedVariant = variant ?? inherited?.document.variant
        let mergedMetrics = metrics?.merging(over: inherited?.document.metrics) ?? inherited?.document.metrics
        let mergedTypography = typography?.merging(over: inherited?.document.typography) ?? inherited?.document.typography
        let solvedPalette: Result<Palette?, DomainError<ColorReason>> =
            switch (seeds, variant) {
            case (nil, nil): .success(inherited?.solvedPalette)
            default: Result { () throws(DomainError<ColorReason>) in try Palette(seeds: mergedSeeds ?? SolvedColorScheme.default.seeds, variant: mergedVariant ?? .fidelity) }
            }
        let resolvedDocument = Self(name: name, id: id, colors: flattened, seeds: mergedSeeds, variant: mergedVariant, metrics: mergedMetrics, typography: mergedTypography)

        return solvedPalette.map { Resolved(document: resolvedDocument, solvedPalette: $0) }.mapError { DomainError<ThemeReason>(document: id, reason: .colorScheme($0)) }
    }

    // --- [TRANSFER]

    public func encoded() throws(DomainError<ThemeReason>) -> Data {
        let data = try DomainError<ThemeReason>.catching(subject: id.uuidString, as: { (error: any Error) in .encoding(error as NSError) }) {
            try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(FiniteFloatEncoder(self))
        }
        return switch data.count {
        case ...Self.maximumDocumentBytes: data
        default: throw .init(document: id, reason: .oversizedDocument(id, bytes: data.count))
        }
    }

    public func duplicate(name: String) -> Self { Self(name: name, parent: parent, colors: colors, seeds: seeds, variant: variant, metrics: metrics, typography: typography) }

    private static func channels(_ color: PerceptualColor) -> SIMD4<Float> {
        let linear = color.linear(.sRGB)
        return SIMD4(Float(linear.x), Float(linear.y), Float(linear.z), Float(color.alpha))
    }

    private static func invalidField(name: String, colors: [Appearance: [Palette.Role: SIMD4<Float>]]) -> (key: CodingKeys, description: String)? {
        let invalidName = name.allSatisfy(\.isWhitespace) ? (CodingKeys.name, "Empty theme name") : nil
        let invalidColor = colors.values.lazy.flatMap(\.values).first { channels in !channels.x.isFinite || !channels.y.isFinite || !channels.z.isFinite || !(0...1).contains(channels.w) }
        return invalidName ?? invalidColor.map { _ in (.colors, "Invalid linear color components") }
    }
}

extension ThemeDocument.Resolved: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { resolved in try resolved.document.encoded() }.suggestedFileName { resolved in resolved.document.name }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ThemeDocumentModifier: ViewModifier {
    @Environment(\.configuredTheme) private var inherited
    @Environment(\.systemAccent) private var systemAccent

    let document: ThemeDocument.Resolved?

    func body(content: Content) -> some View {
        var base = inherited
        base.colors.systemAccent = systemAccent
        return content.environment(\.theme, document?.applying(to: base) ?? base)
    }
}

extension View { public func themeDocument(_ document: ThemeDocument.Resolved) -> some View { modifier(ThemeDocumentModifier(document: document)) } }
