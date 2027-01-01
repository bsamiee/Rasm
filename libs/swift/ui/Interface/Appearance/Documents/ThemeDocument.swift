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
    public enum Appearance: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case all
        case light
        case dark
        case lightIncreasedContrast
        case darkIncreasedContrast

        public static let resolvedCases: [Self] = allCases.filter { $0.traits != nil }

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

    public struct Resolved: Sendable {
        public let source: ThemeDocument
        public let document: ThemeDocument
        public let solvedPalette: Palette?
        public var maximumDocumentBytes = ThemeDocument.maximumDocumentBytes

        public func applying(to inherited: Theme) -> Theme {
            var theme = inherited
            theme.colors = inherited.colors.applying(self)
            theme.typography = document.typography?.merging(over: inherited.typography) ?? inherited.typography
            theme.apply(document.metrics ?? MetricsOverride())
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

    public func duplicate(name: String) -> Self {
        var copy = self
        (copy.id, copy.name) = (UUID(), name)
        return copy
    }

    private static func channels(_ color: PerceptualColor) -> [Double] {
        let rgb = color.linear(.sRGB)
        return [rgb.x, rgb.y, rgb.z, color.alpha] + (color.headroom.map { [$0] } ?? [])
    }

    private static func color(_ channels: [Double]) -> PerceptualColor { PerceptualColor(gamut: .sRGB, linear: SIMD3(channels.prefix(3)), alpha: channels[3], headroom: channels.dropFirst(4).first) }

    private static func flattened<Name: Hashable>(_ layers: [Appearance: [Name: PerceptualColor]], over inherited: [Appearance: [Name: PerceptualColor]]?) -> [Appearance: [Name: PerceptualColor]] {
        Dictionary(
            uniqueKeysWithValues: Appearance.resolvedCases.map { appearance in
                let base = inherited?[appearance] ?? [:]
                return (appearance, appearance.layers.compactMap { layer in layers[layer] }.reduce(base) { result, overrides in result.merging(overrides) { _, child in child } })
            })
    }

    private static func invalidField(name: String, colors: some Sequence<[Double]>, tokens: some Sequence<[Double]>) -> (key: CodingKeys, description: String)? {
        func invalid(_ channels: [Double]) -> Bool {
            !(4...5).contains(channels.count) || !channels.allSatisfy(\.isFinite) || !(0...1).contains(channels[3])
                || channels.dropFirst(4).contains { !(1...Double(Float.greatestFiniteMagnitude)).contains($0) }
        }
        return switch name {
        case _ where name.allSatisfy(\.isWhitespace): (.name, "Empty theme name")
        case _ where colors.contains(where: invalid): (.colors, "Invalid linear color components")
        case _ where tokens.contains(where: invalid): (.tokens, "Invalid linear token components")
        default: nil
        }
    }

    // --- [CODING]

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .schemaVersion)
        switch version {
        case Self.currentVersion: ()
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: fields.codingPath + [CodingKeys.schemaVersion], debugDescription: "Unsupported theme schema version \(version)",
                    underlyingError: InterfaceError.unsupportedVersion(version)))
        }
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let id = try fields.decode(UUID.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        let linearColors = try fields.decodeIfPresent([Appearance: [SolvedColorScheme.Role: [Double]]].self, forKey: .colors) ?? [:]
        let linearTokens = try fields.decodeIfPresent([Appearance: [String: [Double]]].self, forKey: .tokens) ?? [:]
        switch Self.invalidField(name: name, colors: linearColors.values.lazy.flatMap(\.values), tokens: linearTokens.values.lazy.flatMap(\.values)) {
        case let invalid?: throw DecodingError.dataCorruptedError(forKey: invalid.key, in: fields, debugDescription: invalid.description)
        case nil: ()
        }
        self = Self(
            name: name, id: id, parent: try fields.decodeIfPresent(UUID.self, forKey: .parent), colors: linearColors.mapValues { layer in layer.mapValues(Self.color) },
            tokens: linearTokens.mapValues { layer in layer.mapValues(Self.color) }, seeds: try fields.decodeIfPresent([Seed: PerceptualColor].self, forKey: .seeds) ?? [:],
            variant: try fields.decodeIfPresent(SolvedColorScheme.Variant.self, forKey: .variant), metrics: try fields.decodeIfPresent(MetricsOverride.self, forKey: .metrics),
            typography: try fields.decodeIfPresent(Typography.self, forKey: .typography))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let linearColors = colors.mapValues { layer in layer.mapValues(Self.channels) }
        let linearTokens = tokens.mapValues { layer in layer.mapValues(Self.channels) }
        switch Self.invalidField(name: name, colors: linearColors.values.lazy.flatMap(\.values), tokens: linearTokens.values.lazy.flatMap(\.values)) {
        case let invalid?: throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath + [invalid.key], debugDescription: invalid.description))
        case nil: ()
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

    public func encoded(maximumBytes: Int = ThemeDocument.maximumDocumentBytes) throws(InterfaceError) -> Data {
        let data = try InterfaceError.catching(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(self)) { failure in .encoding(id, failure) }
        return try bounded(data, maximumBytes: maximumBytes)
    }

    func bounded(_ data: Data, maximumBytes: Int) throws(InterfaceError) -> Data {
        let limit = max(0, maximumBytes)
        try InterfaceError.require(data.count <= limit, .oversizedDocument(id, bytes: data.count, limit: limit))
        return data
    }

    // --- [FILES]

    private enum Contents: Decodable {
        case document(ThemeDocument)
        case tokens(DesignTokens)

        init(from decoder: any Decoder) throws(any Error) {
            let hasVersion = try decoder.container(keyedBy: CodingKeys.self).contains(.schemaVersion)
            self = try hasVersion ? .document(ThemeDocument(from: decoder)) : .tokens(DesignTokens(from: decoder))
        }
    }

    public init(contentsOf file: URL, identifier: String = DesignTokens.identifier, maximumBytes: Int = ThemeDocument.maximumDocumentBytes) throws(InterfaceError) {
        switch try InterfaceError.decoded(Contents.self, from: Self.data(at: file, maximumBytes: maximumBytes), at: file) {
        case .document(let document): self = document
        case .tokens(let tokens):
            let formats = [UTType.json.preferredFilenameExtension, DesignTokens.contentType.preferredFilenameExtension, "tokens"].compacted().uniqued()
            let name = formats.reduce(file) { file, format in file.pathExtension == format ? file.deletingPathExtension() : file }.lastPathComponent
            self = try InterfaceError.catching(Self(tokens, name: name, identifier: identifier)) { failure in .decoding(file, failure) }
        }
    }

    static func data(at file: URL, maximumBytes: Int) throws(InterfaceError) -> Data {
        let limit = max(0, maximumBytes)
        let (status, data) = try InterfaceError.filing(file) {
            let path = try file.localPath
            let owner = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: [.nonBlocking, .closeOnExec]))
            defer { extendLifetime(owner) }
            let status = try owner.descriptor.stat()
            let size = Int(clamping: status.size)
            let block = max(1, status.preferredIOBlockSize)
            var data = Data()
            while status.type == .regular, size <= limit, data.count <= limit, case let remaining = (data.count <= size ? size : limit) - data.count,
                case let chunk = try owner.descriptor.readData(fromAbsoluteOffset: Int64(data.count), length: remaining < block ? remaining + 1 : block), !chunk.isEmpty
            { data.append(chunk) }
            return (status, data)
        }
        return switch (status.type, max(status.size, Int64(data.count))) {
        case (.regular, ...Int64(limit)): data
        case (.regular, let bytes): throw .oversizedFile(file, bytes: bytes, limit: limit)
        case (_, _): throw .notRegularFile(file)
        }
    }

    // --- [RESOLUTION]

    public func resolve(lookingUp lookup: (UUID) -> Self?) throws(InterfaceError) -> Resolved {
        var memo: [UUID: Result<Resolved, InterfaceError>] = [:]
        return try resolve(lookingUp: lookup, memo: &memo).get()
    }

    func resolve(lookingUp lookup: (UUID) -> Self?, memo: inout [UUID: Result<Resolved, InterfaceError>]) -> Result<Resolved, InterfaceError> {
        memo[id] ?? resolveAncestors(lookingUp: lookup, memo: &memo)
    }

    private func resolveAncestors(lookingUp lookup: (UUID) -> Self?, memo: inout [UUID: Result<Resolved, InterfaceError>]) -> Result<Resolved, InterfaceError> {
        let ancestors = withoutActuallyEscaping(lookup) { lookup in
            let known = memo
            return Array(
                sequence(state: (next: parent, visited: Set([id]))) { state -> Self? in
                    let document = state.next.flatMap { id in known[id] == nil && state.visited.insert(id).inserted ? lookup(id).flatMap { $0.id == id ? $0 : nil } : nil }
                    state.next = document?.parent
                    return document
                })
        }
        let root = ancestors.last ?? self
        let base: Result<Resolved?, InterfaceError> =
            switch root.parent {
            case nil: .success(nil)
            case let parent? where parent == id || ancestors.contains(where: { $0.id == parent }): .failure(.inheritanceCycle(document: root.id, ancestor: parent))
            case let parent?: memo[parent]?.map(Optional.some) ?? .failure(.missingParent(document: root.id, parent: parent))
            }
        let inherited = ancestors.reversed().reduce(base) { resolved, document in
            let result = resolved.flatMap { parent in document.resolving(over: parent) }
            memo[document.id] = result
            return result.map(Optional.some)
        }
        let result = inherited.flatMap { resolving(over: $0) }
        memo[id] = result
        return result
    }

    private func resolving(over inherited: Resolved?) -> Result<Resolved, InterfaceError> {
        let invalid = Self.invalidField(name: name, colors: colors.values.lazy.flatMap(\.values).map(Self.channels), tokens: tokens.values.lazy.flatMap(\.values).map(Self.channels))
        return invalid.map { $0.key == .name ? .failure(.invalidName(id)) : .failure(.invalidColor(id)) } ?? merging(over: inherited)
    }

    private func merging(over inherited: Resolved?) -> Result<Resolved, InterfaceError> {
        let base = inherited?.document
        let merged = Self(
            name: name, id: id, colors: Self.flattened(colors, over: base?.colors), tokens: Self.flattened(tokens, over: base?.tokens), seeds: (base?.seeds ?? [:]).merging(seeds) { _, own in own },
            variant: variant ?? base?.variant, metrics: metrics?.merging(over: base?.metrics) ?? base?.metrics, typography: typography?.merging(over: base?.typography) ?? base?.typography)
        let unchanged = merged.seeds == (base?.seeds ?? [:]) && merged.variant == base?.variant
        let solvedPalette: Result<Palette?, ColorError> =
            unchanged
            ? .success(inherited?.solvedPalette)
            : Result { () throws(ColorError) in
                var solving = SolvedColorScheme.default.configuration.seeds
                merged.seeds.forEach { seed, color in solving[keyPath: seed.path] = color }
                return try Palette(seeds: solving, variant: merged.variant ?? .fidelity)
            }
        return solvedPalette.map { Resolved(source: self, document: merged, solvedPalette: $0) }.mapError { InterfaceError.colorScheme(id, $0) }
    }
}

extension ThemeDocument.Resolved {
    public func css(over inherited: Theme = .default, tokens: [ColorToken] = [], selector: String = ":root", property: (String) -> String = { name in "--\(name.replacing(".", with: "-"))" }) -> String
    {
        let rules = applying(to: inherited).colors.variants().map { appearance, palette in
            let declarations = palette.named(tokens).map { name, color in "  \(property(name)): \(color.css);" }.joined(separator: "\n")
            let rule = "\(selector) {\n\(declarations)\n}"
            return appearance.mediaQuery.map { query in "@media \(query) {\n\(rule)\n}" } ?? rule
        }
        return rules.joined(separator: "\n\n") + "\n"
    }
}

extension ThemeDocument.Resolved: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { resolved in try resolved.document.encoded(maximumBytes: resolved.maximumDocumentBytes) }.suggestedFileName { resolved in resolved.document.name
        }
        DataRepresentation(exportedContentType: DesignTokens.contentType) { resolved in
            try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(resolved.designTokens())
        }.suggestedFileName { resolved in resolved.document.name }
        DataRepresentation(exportedContentType: .css) { resolved in Data(resolved.css().utf8) }.suggestedFileName { resolved in resolved.document.name }
    }
}

struct ThemeDocumentModifier: ViewModifier {
    @Environment(\.systemColors) private var systemColors

    let document: ThemeDocument.Resolved?

    func body(content: Content) -> some View {
        content.theme { theme in
            theme.colors.systemColors = systemColors
            theme = document?.applying(to: theme) ?? theme
            theme.colors.systemColors = nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func themeDocument(_ document: ThemeDocument.Resolved) -> some View { modifier(ThemeDocumentModifier(document: document)) } }
