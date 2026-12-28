public import Foundation
public import MaterialsLayout
public import OrderedCollections
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialDelivery: Sendable {
    public enum Fidelity: String, Decodable, Sendable {
        case kept
        case approximated
        case dropped
    }

    public enum Condition: String, Decodable, Sendable {
        case varies
        case colorVaries = "color_varies"
        case even
        case mixed
        case aboveOne = "above_one"
        case tinted
        case partClear = "part_clear"
        case partScattering = "part_scattering"
        case thin
        case deep
        case covered
    }

    public struct Rule: Decodable, Sendable {
        public let fidelity: Fidelity
        public let when: Condition?
        public let `as`: String?
        public let unit: String?
        public let `extension`: String?
        public let conversion: String?
        public let reason: String?
    }

    public struct Outcome: Identifiable, Sendable {
        public let property: material_property
        public let rule: Rule

        public var id: UInt32 { property.rawValue }
    }

    public let title: String
    let otherwise: Rule
    let rules: [material_property: [Rule]]

    public var properties: [material_property] { rules.filter { _, rules in rules.contains { rule in rule.fidelity != .dropped } }.keys.sorted { one, other in one.rawValue < other.rawValue } }

    func outcomes(for found: MaterialFindings) -> [Outcome] {
        found.mattering.map { property in
            let rule = (rules[property] ?? []).first { rule in rule.when.map { condition in found.meets(condition, property) } ?? true }
            return Outcome(property: property, rule: rule ?? otherwise)
        }
    }
}

struct MaterialFindings: Sendable {
    private static let weights: [material_property: (weight: material_property, lane: Int, isAlways: Bool)] = [
        .conductor: (.conductor, 3, true), .edge_tint: (.conductor, 3, false), .conductor_weight: (.conductor, 3, false), .haze: (.haze, 3, true), .haze_roughness: (.haze, 3, true),
        .haze_anisotropy: (.haze, 3, false), .haze_within: (.haze, 3, false), .transmission: (.transmission, 3, true), .transmission_depth: (.transmission, 3, false), .scattering: (.transmission, 3, false),
        .transmission_scatter_anisotropy: (.transmission, 3, false), .dispersion: (.transmission, 3, false), .thickness: (.transmission, 3, true), .subsurface: (.subsurface, 3, true),
        .subsurface_radius: (.subsurface, 3, false), .subsurface_scatter_anisotropy: (.subsurface, 3, false), .coat: (.coat, 3, true), .coat_roughness: (.coat, 3, true), .coat_ior: (.coat, 3, true),
        .coat_darkening: (.coat, 3, true), .coat_anisotropy: (.coat, 3, false), .coat_thickness: (.coat, 3, false), .coat_slope: (.coat, 3, false), .coat_slope_variance: (.coat, 3, false),
        .coat_slope_covariance: (.coat, 3, false), .fuzz: (.fuzz, 3, true), .fuzz_roughness: (.fuzz, 3, true), .fuzz_lean: (.fuzz, 3, false),
        .thin_film_thickness: (.thin_film_weight, 0, true), .thin_film_ior: (.thin_film_weight, 0, true), .emission: (.emission, 3, true), .glint_roughness: (.glint_density, 0, false),
        .coarse_glint_density: (.glint_density, 0, false), .coarse_glint_roughness: (.coarse_glint_density, 0, false), .coarse_glint_share: (.coarse_glint_density, 0, false),
        .fluorescence: (.fluorescence, 3, true), .fluorescence_band: (.fluorescence, 3, true), .wall: (.wall_depth, 0, false), .wall_share: (.wall_depth, 0, false),
        .wall_from: (.wall_depth, 0, false)
    ]

    let channels: [material_property: MaterialLibrary.Channel]
    let measure: material_measure
    let seen: Set<MaterialDelivery.Condition>

    var mattering: [material_property] {
        channels.values.filter { channel in channel.isStored && matters(channel) }.map(\.property).sorted { one, other in one.rawValue < other.rawValue }
    }

    var varying: [material_property] {
        channels.values.filter { channel in channel.isStored && varies(channel.property) }.map(\.property).sorted { one, other in one.rawValue < other.rawValue }
    }

    func range(_ property: material_property, lane: Int) -> ClosedRange<Float> {
        let index = Int(property.rawValue) + lane
        let (least, most) = (measure.least.float(at: index), measure.most.float(at: index))
        return least...max(least, most)
    }

    func constant(_ property: material_property, lane: Int) -> Float? {
        let range = range(property, lane: lane)
        return range.lowerBound == range.upperBound ? range.lowerBound : nil
    }

    func isEndless(_ property: material_property) -> Bool {
        (0..<(channels[property].flatMap { channel in channel.isStored ? channel.lanes : nil } ?? 0)).contains { lane in
            let range = range(property, lane: lane)
            return max(abs(range.lowerBound), abs(range.upperBound)) == .greatestFiniteMagnitude
        }
    }

    func reaches(_ property: material_property) -> Bool { Self.weights[property].map { gate in range(gate.weight, lane: gate.lane).upperBound > 0 } ?? true }

    func statement(for delivery: MaterialDelivery?, over domain: MaterialProgram.Domain, besides others: Set<material_property> = []) -> OrderedDictionary<String, String> {
        let lost = delivery?.outcomes(for: self).filter { outcome in outcome.rule.fidelity == .dropped }.map(\.property) ?? []
        return OrderedDictionary(uniqueKeysWithValues: fields(over: domain, white: nil, where: others.union(lost).contains))
    }

    private func varies(_ property: material_property, lanes: Int = 4) -> Bool { (0..<min(lanes, channels[property]?.lanes ?? 0)).contains { lane in constant(property, lane: lane) == nil } }

    private func matters(_ channel: MaterialLibrary.Channel) -> Bool {
        let property = channel.property
        let isStated = varies(property) || (0..<channel.lanes).contains { lane in constant(property, lane: lane) != channel.unformed[lane] }
        return switch (property, Self.weights[property]) {
        case (.coat_height, _): seen.contains(.covered)
        case (_, let gate?): range(gate.weight, lane: gate.lane).upperBound > 0 && (gate.isAlways || isStated)
        case (_, nil): isStated
        }
    }

    func meets(_ condition: MaterialDelivery.Condition, _ property: material_property) -> Bool {
        switch condition {
        case .varies: varies(property)
        case .colorVaries: varies(property, lanes: 3)
        case .even: !varies(property)
        case .mixed, .partClear, .partScattering, .covered: seen.contains(condition)
        case .aboveOne: (0..<3).contains { lane in range(property, lane: lane).upperBound > 1 }
        case .tinted: (0..<3).contains { lane in range(property, lane: lane) != 1...1 }
        case .thin: range(.geometry_thin_walled, lane: 0).upperBound > 0
        case .deep: range(property, lane: 0).upperBound == 0 && range(.geometry_thin_walled, lane: 0).lowerBound < 1
        }
    }
}

// --- [LISTING] -------------------------------------------------------------------------

extension MaterialDelivery {
    fileprivate struct Row: Decodable {
        let title: String
        let otherwise: Rule
        let properties: [String: [Rule]]
    }

    struct Listing: Decodable { fileprivate let deliveries: [String: Row]? }

    static func listed(in listings: [Listing], naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) -> OrderedDictionary<String, Self> {
        let stated = listings.lazy.compactMap(\.deliveries).first ?? [:]
        let deliveries = stated.sorted { one, other in one.key < other.key }.map { name, row in
            let rules = row.properties.compactMap { property, rules in channels[property].map { channel in (channel.property, rules) } }
            return (name, Self(title: row.title, otherwise: row.otherwise, rules: Dictionary(uniqueKeysWithValues: rules)))
        }
        return OrderedDictionary(uniqueKeysWithValues: deliveries)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary.Channel { var isStored: Bool { Int(property.rawValue) * MemoryLayout<Float>.size < MemoryLayout<material_texel>.size } }

extension material_texel { func float(at index: Int) -> Float { withUnsafeBytes(of: self) { bytes in unsafe bytes.load(fromByteOffset: index * MemoryLayout<Float>.stride, as: Float.self) } } }
