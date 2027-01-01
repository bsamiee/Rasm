internal import Encoding
internal import Files
internal import Foundation
public import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RULES]

public struct MaterialDelivery: Sendable {
    public enum Fidelity: String, Decodable, Sendable {
        case kept
        case approximated
        case dropped
    }

    public enum Condition: String, CaseIterable, Decodable, Sendable {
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

    public struct Rule: Decodable, Equatable, Sendable {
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

    public var properties: [material_property] {
        rules.compactMap { property, rules in rules.contains { rule in rule.fidelity != .dropped } ? property : nil }.sorted { one, other in one.rawValue < other.rawValue }
    }

    func outcomes(for found: MaterialFindings) -> [Outcome] { found.mattering.map { channel in Outcome(property: channel.property, rule: rule(for: channel.property, in: found)) } }

    func rule(for property: material_property, in found: MaterialFindings) -> Rule {
        rules[property]?.first { rule in rule.when.map { condition in found.meets(condition, property) } ?? true } ?? otherwise
    }
}

// --- [FINDINGS]

struct MaterialFindings: Sendable {
    let library: MaterialLibrary
    let measure: material_measure
    let cost: material_cost
    let isPartial: Bool
    var seen: Set<MaterialDelivery.Condition> = []
    var isCut = false

    init(_ measure: material_measure, over domain: MaterialProgram.Domain, in library: MaterialLibrary, cost: material_cost = .init()) throws(RenderingError) {
        try RenderingError.require(measure.most.coverage > 0, .requiredInput)
        (self.library, self.measure, self.cost, isPartial) = (library, measure, cost, domain.isPartial)
        try library.independent.forEach { channel throws(RenderingError) in
            try channel.components.enumerated().forEach { lane, component throws(RenderingError) in
                try RenderingError.require(
                    measure.least[component] <= measure.most[component], .invalid, at: "\(channel.exchange).\(lane)", stating: "\(channel.exchange) was measured with bounds out of order")
            }
        }
    }

    var mattering: [MaterialLibrary.Channel] { library.stored.filter(matters) }

    func range(at component: Int) -> ClosedRange<Float> {
        let least = isCut && component == Int(material_property.coverage.rawValue) ? 0 : measure.least[component]
        return least...measure.most[component]
    }
    func range(_ property: material_property, lane: Int = 0) -> ClosedRange<Float> { range(at: Int(property.rawValue) + lane) }

    func constant(at component: Int) -> Float? {
        let range = range(at: component)
        return range.lowerBound == range.upperBound ? range.lowerBound : nil
    }

    func varies(_ property: material_property, lanes: Int = 4) -> Bool { components(of: property, lanes).contains { component in constant(at: component) == nil } }

    func reaches(_ property: material_property) -> Bool { library.weights[property].map { gate in range(at: gate.lane.component).upperBound > 0 } ?? true }

    func isEndless(_ property: material_property) -> Bool {
        library.properties[property].map { channel in
            !channel.isBounded && (!channel.isStored || channel.components.contains { component in max(abs(measure.least[component]), abs(measure.most[component])) == .greatestFiniteMagnitude })
        } ?? false
    }

    func lanes(in rows: UInt64) -> [material_lane] {
        let masked = isPartial && rows != 0
        let varying = rows & measure.varying | (masked ? material_property.coverage.rows : 0)
        return library.independent.lazy.filter { channel in channel.property.rows & varying != 0 }.flatMap { channel in
            channel.components.enumerated().compactMap { lane, component in
                constant(at: component) == nil || masked && channel.property == .coverage ? material_lane(property: channel.property, lane: UInt32(lane), least: 0, most: 0) : nil
            }
        }
    }

    private func components(of property: material_property, _ lanes: Int = 3) -> Range<Int> { library.properties[property]?.components.prefix(lanes) ?? 0..<0 }

    func meets(_ condition: MaterialDelivery.Condition, _ property: material_property) -> Bool {
        switch condition {
        case .varies: varies(property)
        case .colorVaries: varies(property, lanes: 3)
        case .even: !varies(property)
        case .mixed, .partClear, .partScattering, .covered: seen.contains(condition)
        case .aboveOne: components(of: property).contains { component in range(at: component).upperBound > 1 }
        case .tinted: components(of: property).contains { component in range(at: component) != 1...1 }
        case .thin: range(.geometry_thin_walled).upperBound > 0
        case .deep: range(property).upperBound == 0 && range(.geometry_thin_walled).lowerBound < 1
        }
    }

    private func matters(_ channel: MaterialLibrary.Channel) -> Bool {
        let isStated = channel.components.enumerated().contains { lane, component in constant(at: component) != channel.unformed[lane] }
        return switch channel.property {
        case .coat_height: seen.contains(.covered)
        case let property: reaches(property) && (isStated || library.weights[property]?.isAlways == true)
        }
    }
}

extension MaterialDelivery.Condition {
    var rows: UInt64 {
        switch self {
        case .mixed: material_property.base.rows | material_property.conductor.rows | material_property.conductor_weight.rows
        case .partClear: material_property.transmission.rows
        case .partScattering: material_property.subsurface.rows
        case .covered: material_property.height.rows | material_property.coat_height.rows
        case .varies, .colorVaries, .even, .aboveOne, .tinted, .thin, .deep: 0
        }
    }

    func holds(_ texel: material_texel) -> Bool {
        let (surface, part) = (texel.surface, { (share: Float) in share > 0 && share < 1 })
        switch self {
        case .mixed:
            let apart = simd_abs(surface.base * surface.base.w - surface.conductor * surface.conductor_weight)
            return part(surface.conductor.w) && max(apart.x, apart.y, apart.z) > 1 / Float(UInt8.max)
        case .partClear: return part(surface.transmission.w)
        case .partScattering: return part(surface.subsurface.w)
        case .covered: return texel.height != texel.coat_height
        case .varies, .colorVaries, .even, .aboveOne, .tinted, .thin, .deep: return false
        }
    }

    func verdict(on found: MaterialFindings) -> Bool? {
        let (least, most) = (found.measure.least, found.measure.most)
        return switch self {
        case .mixed where least.surface.conductor.w >= 1 || most.surface.conductor.w <= 0: false
        case .partClear where least.surface.transmission.w >= 1 || most.surface.transmission.w <= 0: false
        case .partScattering where least.surface.subsurface.w >= 1 || most.surface.subsurface.w <= 0: false
        case .partClear, .partScattering, .covered: holds(least) || holds(most) ? true : rows & found.measure.varying == 0 ? false : nil
        case .mixed: rows & found.measure.varying == 0 ? holds(least) : nil
        case .varies, .colorVaries, .even, .aboveOne, .tinted, .thin, .deep: false
        }
    }
}

// --- [LISTING]

struct Interchange: Decodable {
    struct Channel: Codable, Equatable {
        let name: String
        let title: String?
        let exchange: String
        let inputs: [String]
        let property: UInt32
        let lanes: Int
        let color: Bool
        let derived: Bool
        let transform: String?
        let code: String
        let meaning: String
        let unformed: [Float]
        let sources: [String]
        let unit: UInt32
        let least: Float?
        let most: Float?

        var resolved: material_property {
            get throws(RenderingError) {
                try RenderingError.require(material_property(rawValue: property), or: .refused(.init(.unknown, at: "channels.\(name)", stating: "\(name) has no property \(property)")))
            }
        }
    }

    struct Weighed: Decodable, Equatable {
        let always: [String]?
        let changed: [String]?
    }

    struct Input: Decodable, Equatable {
        let unit: UInt32
        let code: String?
        let least: Double
        let most: Double
    }

    struct Record: Decodable {
        struct Parameter: Decodable {
            let path: String
            let input: Input?
        }

        let name: String
        let parameters: [Parameter]?
    }

    let channels: [Channel]?
    let profiles: [String: [TextureProfile.Row]]?
    let deliveries: [String: MaterialDelivery.Row]?
    let weights: [String: Weighed]?
    let records: [Record]?
}

struct Listing {
    let place: String
    let text: Data
    let interchange: Interchange

    init(_ source: MaterialLibrary.Source, at index: Int) throws(RenderingError) {
        (place, text) =
            switch source {
            case .bytes(let data): ("shaders[\(index)].listing", data)
            case .file(let url):
                (
                    url.path(percentEncoded: false),
                    try [url].withSecurityScope { () throws(RenderingError) in try RenderingError.bridging(as: { error in .libraryNotFound(url, error) }, { try Data(contentsOf: url) }) }
                )
            }
        interchange = try RenderingError.bridging(
            as: { [place] error in .refused(.init(.malformed, at: place, stating: "\(error)")) }, { [text] in try JSONDecoder().decode(Interchange.self, from: text) })
    }
}

extension MaterialDelivery {
    struct Row: Decodable, Equatable {
        let title: String
        let otherwise: Rule
        let properties: [String: [Rule]]
    }

    init(_ row: Row, naming channels: OrderedDictionary<String, MaterialLibrary.Channel>) throws(RenderingError) {
        (title, otherwise) = (row.title, row.otherwise)
        rules = try channels.settled(row.properties.sorted { one, other in one.key < other.key }, in: row.title)
    }
}

extension MaterialLibrary {
    struct Weight: Equatable, Sendable {
        let lane: TextureProfile.Lane
        let isAlways: Bool
    }

    static func weights(in listed: OrderedDictionary<String, Interchange.Weighed>, naming channels: OrderedDictionary<String, Channel>) throws(RenderingError) -> [material_property: Weight] {
        let rows = try listed.elements.map { address, row throws(RenderingError) -> [(key: String, value: Weight)] in
            let lane = try TextureProfile.Lane(address, naming: channels)
            return [(row.always, true), (row.changed, false)].flatMap { names, isAlways in (names ?? []).map { name in (key: name, value: Weight(lane: lane, isAlways: isAlways)) } }
        }
        return try channels.settled(rows.flatMap(\.self), in: "weights")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [Listing] {
    func merged<Row: Equatable>(_ section: String, _ rows: (Interchange) -> [String: Row]?) throws(RenderingError) -> OrderedDictionary<String, Row> {
        try merged(section, ordered: { listed in (rows(listed) ?? [:]).sorted { one, other in one.key < other.key } })
    }

    func inputs() throws(RenderingError) -> OrderedDictionary<String, Interchange.Input> {
        try merged(
            "records",
            ordered: { listed in
                (listed.records ?? []).flatMap { record in (record.parameters ?? []).compactMap { row in row.input.map { input in (key: "\(record.name).\(row.path)", value: input) } } }
            })
    }

    func channels() throws(RenderingError) -> OrderedDictionary<String, MaterialLibrary.Channel> {
        let named = try merged("channels", ordered: { listed in (listed.channels ?? []).map { channel in (key: channel.name, value: channel) } })
        let channels = try named.elements.map { name, channel throws(RenderingError) in (name, try MaterialLibrary.Channel(channel, in: named)) }
        return OrderedDictionary(uniqueKeysWithValues: channels)
    }

    private func merged<Row: Equatable>(_ section: String, ordered rows: (Interchange) -> [(key: String, value: Row)]) throws(RenderingError) -> OrderedDictionary<String, Row> {
        var merged: OrderedDictionary<String, (row: Row, place: String)> = [:]
        try forEach { listing throws(RenderingError) in
            try rows(listing.interchange).forEach { name, row throws(RenderingError) in
                let first = merged.updateValue(forKey: name, default: (row, listing.place)) { $0 }
                try RenderingError.require(first.row == row, .repeated, at: "\(section).\(name)", stating: "\(first.place) and \(listing.place) state different values")
            }
        }
        return merged.mapValues(\.row)
    }
}

extension OrderedDictionary<String, MaterialLibrary.Channel> {
    func channel(_ name: String) throws(RenderingError) -> MaterialLibrary.Channel {
        let channel = self[name] ?? values.first { channel in channel.exchange == name }
        return try RenderingError.require(channel, or: .refused(.init(.unknown, at: name, stating: "No listing names the channel \(name)")))
    }

    func settled<Stated: Equatable>(_ rows: [(key: String, value: Stated)], in section: String) throws(RenderingError) -> [material_property: Stated] {
        let named = try rows.map { row throws(RenderingError) in (try channel(row.key).property, row) }
        return try Dictionary(named) { first, next throws(RenderingError) in
            try RenderingError.require(first.value == next.value, .repeated, at: "\(section).\(next.key)", stating: "\(section) states different values for \(next.key)")
            return first
        }.mapValues(\.value)
    }
}

extension MaterialLibrary.Channel {
    fileprivate init(_ listed: Interchange.Channel, in channels: OrderedDictionary<String, Interchange.Channel>) throws(RenderingError) {
        let (least, most) = (listed.least ?? -.greatestFiniteMagnitude, listed.most ?? .greatestFiniteMagnitude)
        let place = "channels.\(listed.name)"
        sources = try listed.sources.map { source throws(RenderingError) in
            let input = try RenderingError.require(channels[source], or: .refused(.init(.unknown, at: place, stating: "\(place) reads \(source), which no channel states")))
            try RenderingError.require(!input.derived, .invalid, at: place, stating: "\(place) needs a stored channel as its source")
            return try input.resolved
        }
        unit = try parameter_unit(listed.unit, at: place)
        property = try listed.resolved
        let stored = Int(property.rawValue) < Int(material_texel_rows) * SIMD4<Float>.scalarCount
        try RenderingError.require(
            listed.lanes == Int(property.lanes) && property.lanes > 0 && listed.derived != stored, .invalid, at: place, stating: "\(listed.name) disagrees with the texel layout")
        try RenderingError.require(least <= most, .invalid, at: place, stating: "\(listed.name) lists bounds out of order")
        (self.listed, limits) = (listed, least...most)
        unformed = listed.unformed.prefix(listed.lanes).enumerated().reduce(into: .zero) { held, lane in held[lane.offset] = lane.element }
    }

    var isStored: Bool { !listed.derived }
    var isBounded: Bool { limits.lowerBound > -.greatestFiniteMagnitude && limits.upperBound < .greatestFiniteMagnitude }
    var components: Range<Int> { Int(listed.property)..<(Int(listed.property) + listed.lanes) }
}
