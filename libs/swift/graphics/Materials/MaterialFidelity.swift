public import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout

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
    let library: MaterialLibrary
    let measure: material_measure
    let seen: Set<MaterialDelivery.Condition>

    var stored: [MaterialLibrary.Channel] { library.channels.values.filter(\.isStored).sorted { one, other in one.property.rawValue < other.property.rawValue } }
    var mattering: [material_property] { stored.filter(matters).map(\.property) }
    var varying: [material_property] { stored.map(\.property).filter { property in varies(property) } }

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
        let lanes: Int = library.properties[property].flatMap { channel in channel.isStored ? channel.lanes : nil } ?? 0
        return (0..<lanes).contains { lane in
            let range = range(property, lane: lane)
            return max(abs(range.lowerBound), abs(range.upperBound)) == .greatestFiniteMagnitude
        }
    }

    func reaches(_ property: material_property) -> Bool { library.weights[property].map { gate in range(gate.lane.property, lane: gate.lane.index).upperBound > 0 } ?? true }

    func statement(for delivery: MaterialDelivery?, over domain: MaterialProgram.Domain, besides others: Set<material_property> = []) -> OrderedDictionary<String, String> {
        let lost = delivery?.outcomes(for: self).filter { outcome in outcome.rule.fidelity == .dropped }.map(\.property) ?? []
        return OrderedDictionary(uniqueKeysWithValues: fields(over: domain, white: nil, where: others.union(lost).contains))
    }

    private func varies(_ property: material_property, lanes: Int = 4) -> Bool { (0..<min(lanes, library.properties[property]?.lanes ?? 0)).contains { lane in constant(property, lane: lane) == nil } }

    private func matters(_ channel: MaterialLibrary.Channel) -> Bool {
        let property = channel.property
        let isStated = varies(property) || (0..<channel.lanes).contains { lane in constant(property, lane: lane) != channel.unformed[lane] }
        return property == .coat_height ? seen.contains(.covered) : reaches(property) && (isStated || library.weights[property]?.isAlways == true)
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

struct Interchange: Decodable {
    struct Weighed: Decodable {
        let always: [String]?
        let changed: [String]?
    }

    let profiles: [String: [TextureProfile.Row]]?
    let deliveries: [String: MaterialDelivery.Row]?
    let weights: [String: Weighed]?
}

extension MaterialDelivery {
    struct Row: Decodable {
        let title: String
        let otherwise: Rule
        let properties: [String: [Rule]]
    }

    init(_ row: Row, naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) {
        (title, otherwise) = (row.title, row.otherwise)
        rules = Dictionary(uniqueKeysWithValues: row.properties.compactMap { property, rules in channels[property].map { channel in (channel.property, rules) } })
    }
}

extension MaterialLibrary {
    struct Weight: Sendable {
        let lane: TextureProfile.Lane
        let isAlways: Bool
    }

    static func weights(in listed: OrderedDictionary<String, Interchange.Weighed>, naming channels: OrderedDictionary<String, Channel>) throws(RenderingError) -> [material_property: Weight] {
        let rows = try listed.map { address, row throws(RenderingError) -> [(material_property, Weight)] in
            let lane = try TextureProfile.Lane(address, naming: channels)
            let always: [(String, Bool)] = (row.always ?? []).map { name in (name, true) }
            let changed: [(String, Bool)] = (row.changed ?? []).map { name in (name, false) }
            return (always + changed).compactMap { name, isAlways in channels[name].map { channel in (channel.property, Weight(lane: lane, isAlways: isAlways)) } }
        }
        return Dictionary(rows.joined()) { first, _ in first }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary.Channel { var isStored: Bool { Int(property.rawValue) * MemoryLayout<Float>.size < MemoryLayout<material_texel>.size } }

extension material_texel {
    private var core: material_highlight { material_highlight_resolved(material_exchange_stated(surface.roughness, surface.anisotropy), slope_variance, slope_covariance) }
    private var broad: material_highlight { material_highlight_resolved(material_exchange_stated(surface.haze_roughness, surface.haze_anisotropy), slope_variance, slope_covariance) }
    private var outer: material_highlight { material_highlight_resolved(material_exchange_stated(surface.coat_roughness, surface.coat_anisotropy), coat_slope_variance, coat_slope_covariance) }
    private var joined: material_highlight { material_highlight_resolved(material_exchange_highlight(surface), slope_variance, slope_covariance) }

    func float(at index: Int) -> Float { withUnsafeBytes(of: self) { bytes in unsafe bytes.load(fromByteOffset: index * MemoryLayout<Float>.stride, as: Float.self) } }

    func values(of property: material_property) -> SIMD4<Float> {
        func width(_ highlight: material_highlight) -> SIMD4<Float> { SIMD4(highlight.roughness, 0, 0, 0) }
        func direction(_ highlight: material_highlight) -> SIMD4<Float> {
            let facts = material_moment_direction(highlight.moment)
            return SIMD4(facts.x, facts.y, 0, 0)
        }
        func normal(_ slope: packed_float2) -> SIMD4<Float> { SIMD4(SIMD3(material_slope_normal(slope)), 0) }
        switch property {
        case .color:
            let color = shading_surface_color(surface.base, surface.conductor, surface.conductor_weight, surface.haze, surface.haze_within)
            return SIMD4(SIMD3(color), surface.opacity)
        case .geometry_normal: return normal(slope)
        case .geometry_coat_normal: return normal(coat_slope)
        case .resolved_roughness: return width(core)
        case .haze_resolved_roughness: return width(broad)
        case .coat_resolved_roughness: return width(outer)
        case .joined_roughness: return width(joined)
        case .direction: return direction(core)
        case .haze_direction: return direction(broad)
        case .coat_direction: return direction(outer)
        case .joined_direction: return direction(joined)
        default:
            let (first, count) = (Int(property.rawValue), MemoryLayout<material_texel>.size / MemoryLayout<Float>.size)
            return (0..<max(0, min(4, count - first))).reduce(into: .zero) { held, lane in held[lane] = float(at: first + lane) }
        }
    }
}
