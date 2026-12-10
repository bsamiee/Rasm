public import CoreTransferable
internal import Encoding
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

        public var layers: [Self] {
            switch self {
                case .all: [.all]
                case .light, .dark: [.all, self]
                case .lightIncreasedContrast: [.all, .light, self]
                case .darkIncreasedContrast: [.all, .dark, self]
            }
        }
    }

    private typealias LinearColors = [Appearance: [Palette.Role: SIMD4<Float>]]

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
        name: String,
        id: UUID = UUID(),
        parent: UUID? = nil,
        colors: [Appearance: [Palette.Role: PerceptualColor]] = [:],
        seeds: SchemeSeeds? = nil,
        variant: SchemeVariant? = nil,
        metrics: MetricsOverride? = nil,
        typography: Typography? = nil,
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
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: fields.codingPath + [CodingKeys.schemaVersion],
                    debugDescription: "Unsupported theme schema version \(version)",
                    underlyingError: ThemeError(subject: String(version), reason: .unsupportedVersion(version)),
                )
            )
        }
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let id = try fields.decode(UUID.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        guard !name.allSatisfy(\.isWhitespace) else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: fields, debugDescription: "Empty theme name")
        }
        let linearColors = try fields.decodeIfPresent(LinearColors.self, forKey: .colors) ?? [:]
        guard linearColors.values.lazy.flatMap(\.values).allSatisfy(Self.isValidColor) else {
            throw DecodingError.dataCorruptedError(forKey: .colors, in: fields, debugDescription: "Invalid linear color components")
        }
        let decodedColors = linearColors.mapValues { layer in
            layer.mapValues { channels in
                PerceptualColor(
                    gamut: .sRGB,
                    linear: SIMD3(Double(channels.x), Double(channels.y), Double(channels.z)),
                    alpha: Double(channels.w),
                )
            }
        }
        self.init(
            name: name,
            id: id,
            parent: try fields.decodeIfPresent(UUID.self, forKey: .parent),
            colors: decodedColors,
            seeds: try fields.decodeIfPresent(SchemeSeeds.self, forKey: .seeds),
            variant: try fields.decodeIfPresent(SchemeVariant.self, forKey: .variant),
            metrics: try fields.decodeIfPresent(MetricsOverride.self, forKey: .metrics),
            typography: try fields.decodeIfPresent(Typography.self, forKey: .typography),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        guard !name.allSatisfy(\.isWhitespace) else {
            throw EncodingError.invalidValue(
                name,
                .init(codingPath: encoder.codingPath + [CodingKeys.name], debugDescription: "Empty theme name"),
            )
        }
        let linearColors: LinearColors = colors.mapValues { layer in
            layer.mapValues(Self.channels)
        }
        guard linearColors.values.lazy.flatMap(\.values).allSatisfy(Self.isValidColor) else {
            throw EncodingError.invalidValue(
                linearColors,
                .init(codingPath: encoder.codingPath + [CodingKeys.colors], debugDescription: "Invalid linear color components"),
            )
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
            let basePalette = solvedPalette ?? inherited.colors
            let roleOverrides: [Palette.Role: AdaptiveColor] = Dictionary(
                uniqueKeysWithValues: Palette.Role.allCases.compactMap { role in
                    let light = document.colors[.light]?[role]
                    let dark = document.colors[.dark]?[role]
                    let lightIC = document.colors[.lightIncreasedContrast]?[role]
                    let darkIC = document.colors[.darkIncreasedContrast]?[role]
                    guard light != nil || dark != nil || lightIC != nil || darkIC != nil else { return nil }
                    let base = basePalette[role]
                    return (
                        role,
                        AdaptiveColor(
                            light: light ?? base.light,
                            dark: dark ?? base.dark,
                            lightIncreasedContrast: lightIC ?? light ?? base.lightIncreasedContrast,
                            darkIncreasedContrast: darkIC ?? dark ?? base.darkIncreasedContrast,
                        ),
                    )
                }
            )
            let palette = Palette(
                standardScheme: basePalette.standardScheme,
                highContrastScheme: basePalette.highContrastScheme,
                overrides: basePalette.overrides.merging(roleOverrides) { _, child in child },
            )
            let density = document.metrics?.density ?? inherited.surface.defaultDensity
            let baseSpacing = document.metrics?.density?.spacingScale ?? inherited.spacing
            let spacing = baseSpacing.with(
                item: document.metrics?.itemSpacing,
                contentPadding: document.metrics?.contentPadding,
            )
            let baseRadii = document.metrics?.density?.cornerRadii ?? inherited.radii
            let radii = baseRadii.with(fixedRadius: document.metrics?.cornerRadius)
            let typography = document.typography?.merging(over: inherited.typography) ?? inherited.typography
            let surface = SurfaceConfiguration(
                defaultDensity: density,
                usesConcentricCorners: document.metrics?.cornerRadius == nil ? inherited.surface.usesConcentricCorners : false,
                interactiveGlassByDefault: inherited.surface.interactiveGlassByDefault,
            )
            return Theme(
                colors: palette,
                typography: typography,
                spacing: spacing,
                radii: radii,
                elevation: inherited.elevation,
                motion: inherited.motion,
                surface: surface,
            )
        }
    }

    public func resolve(lookingUp lookup: (UUID) -> Self?) throws(ThemeError) -> Resolved {
        var memo: [UUID: Result<Resolved, ThemeError>] = [:]
        return try resolve(lookingUp: lookup, memo: &memo).get()
    }

    package func resolve(
        lookingUp lookup: (UUID) -> Self?,
        memo: inout [UUID: Result<Resolved, ThemeError>],
    ) -> Result<Resolved, ThemeError> {
        if let cached = memo[id] { return cached }
        func collectChain(
            _ chain: [Self],
            visited: Set<UUID>,
        ) -> Result<(ancestors: [Self], inherited: Resolved?), ThemeError> {
            guard let child = chain.last, let parentID = child.parent else {
                return .success((chain, nil))
            }
            if let cached = memo[parentID] {
                return cached.map { resolved in (chain, resolved) }
            }
            guard !visited.contains(parentID) else {
                return .failure(ThemeError(document: child.id, reason: .inheritanceCycle(document: child.id, ancestor: parentID)))
            }
            guard let ancestor = lookup(parentID), ancestor.id == parentID else {
                return .failure(ThemeError(document: child.id, reason: .missingParent(document: child.id, parent: parentID)))
            }
            return collectChain(chain + [ancestor], visited: visited.union([parentID]))
        }
        let collected = collectChain([self], visited: [id])
        let result: Result<Resolved, ThemeError> = collected.flatMap { chain, base in
            let ancestors = chain.dropFirst().reversed()
            let foldedParent: Result<Resolved?, ThemeError> = ancestors.reduce(.success(base)) { acc, ancestor in
                acc.flatMap { currentInherited in
                    let resolved = ancestor.resolving(over: currentInherited)
                    memo[ancestor.id] = resolved
                    return resolved.map(Optional.some)
                }
            }
            return foldedParent.flatMap { inherited in resolving(over: inherited) }
        }
        memo[id] = result
        return result
    }

    private func resolving(over inherited: Resolved?) -> Result<Resolved, ThemeError> {
        guard !name.allSatisfy(\.isWhitespace) else {
            return .failure(ThemeError(document: id, reason: .invalidName(id)))
        }
        guard colors.values.lazy.flatMap(\.values).allSatisfy({ color in Self.isValidColor(Self.channels(color)) }) else {
            return .failure(ThemeError(document: id, reason: .invalidColor(id)))
        }
        let flattened = Dictionary(
            uniqueKeysWithValues: Appearance.resolvedCases.map { appearance in
                let base = inherited?.document.colors[appearance] ?? [:]
                let merged = appearance.layers
                    .compactMap { layer in colors[layer] }
                    .reduce(base) { result, overrides in result.merging(overrides) { _, child in child } }
                return (appearance, merged)
            }
        )
        let mergedSeeds = seeds ?? inherited?.document.seeds
        let mergedVariant = variant ?? inherited?.document.variant
        let mergedMetrics = metrics?.merging(over: inherited?.document.metrics) ?? inherited?.document.metrics
        let mergedTypography = typography?.merging(over: inherited?.document.typography) ?? inherited?.document.typography
        let solvedPalette: Result<Palette?, ColorError> =
            switch (seeds, variant) {
                case (nil, nil): .success(inherited?.solvedPalette)
                default:
                    Result { () throws(ColorError) in
                        try mergedSeeds.map { activeSeeds throws(ColorError) in
                            try Palette(seeds: activeSeeds, variant: mergedVariant ?? .fidelity)
                        }
                    }
            }
        let resolvedDocument = Self(
            name: name,
            id: id,
            colors: flattened,
            seeds: mergedSeeds,
            variant: mergedVariant,
            metrics: mergedMetrics,
            typography: mergedTypography,
        )

        return
            solvedPalette
            .map { Resolved(document: resolvedDocument, solvedPalette: $0) }
            .mapError { ThemeError(document: id, reason: .colorScheme(cause: $0)) }
    }

    // --- [TRANSFER]

    public func encoded() throws(ThemeError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let outcome = Result { try encoder.encode(FiniteFloatEncoder(self)) }
            .mapError { error in ThemeError(document: id, reason: .encoding(cause: error as NSError)) }
        let data = try outcome.get()
        guard data.count <= Self.maximumDocumentBytes else {
            throw ThemeError(document: id, reason: .oversizedDocument(id, bytes: data.count))
        }
        return data
    }

    public func duplicate(name: String) -> Self {
        Self(
            name: name,
            parent: parent,
            colors: colors,
            seeds: seeds,
            variant: variant,
            metrics: metrics,
            typography: typography,
        )
    }

    private static func channels(_ color: PerceptualColor) -> SIMD4<Float> {
        let linear = color.linear(.sRGB)
        return SIMD4(Float(linear.x), Float(linear.y), Float(linear.z), Float(color.alpha))
    }

    private static func isValidColor(_ channels: SIMD4<Float>) -> Bool {
        channels.x.isFinite && channels.y.isFinite && channels.z.isFinite && (0...1).contains(channels.w)
    }
}

extension ThemeDocument.Resolved: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { resolved in
            try resolved.document.encoded()
        }
        .suggestedFileName { resolved in resolved.document.name }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ThemeDocumentModifier: ViewModifier {
    @Environment(\.theme) private var inherited

    let document: ThemeDocument.Resolved

    func body(content: Content) -> some View {
        content.theme(document.applying(to: inherited))
    }
}

extension View {
    public func theme(_ document: ThemeDocument.Resolved) -> some View {
        modifier(ThemeDocumentModifier(document: document))
    }
}
