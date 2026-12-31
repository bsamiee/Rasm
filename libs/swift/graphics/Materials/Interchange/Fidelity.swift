internal import Encoding
internal import Files
internal import Foundation
public import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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

    public var properties: [material_property] { rules.filter { _, rules in rules.contains { rule in rule.fidelity != .dropped } }.keys.sorted { one, other in one.rawValue < other.rawValue } }

    func outcomes(for found: MaterialFindings) -> [Outcome] { found.mattering.map { channel in Outcome(property: channel.property, rule: rule(for: channel.property, in: found)) } }

    func rule(for property: material_property, in found: MaterialFindings) -> Rule {
        (rules[property] ?? []).first { rule in rule.when.map { condition in found.meets(condition, property) } ?? true } ?? otherwise
    }
}

// --- [FINDINGS]

struct MaterialFindings: Sendable {
    let library: MaterialLibrary
    let measure: material_measure
    let isPartial: Bool
    var seen: Set<MaterialDelivery.Condition> = []
    var isCut = false

    init(_ measure: material_measure, over domain: MaterialProgram.Domain, in library: MaterialLibrary) throws(RenderingError) {
        try RenderingError.require(measure.most.coverage > 0, .requiredInput)
        (self.library, self.measure, isPartial) = (library, measure, domain.isPartial)
        try stored.forEach { channel throws(RenderingError) in
            try channel.components.enumerated().forEach { lane, component throws(RenderingError) in
                try RenderingError.require(
                    measure.least[component] <= measure.most[component], .invalid, at: "\(channel.exchange).\(lane)", stating: "\(channel.exchange) was measured with bounds out of order")
            }
        }
    }

    var stored: [MaterialLibrary.Channel] { library.channels.values.filter(\.isStored).sorted { one, other in one.property.rawValue < other.property.rawValue } }
    var mattering: [MaterialLibrary.Channel] { stored.filter(matters) }
    var independent: [MaterialLibrary.Channel] { stored.filter { channel in !stored.contains { other in other.components != channel.components && other.components.contains(channel.components) } } }

    // --- [RANGES]

    func range(at component: Int) -> ClosedRange<Float> { measure.least[component]...measure.most[component] }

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
        let read = isPartial && rows != 0 ? rows | library.rows(of: [.coverage]) : rows
        return independent.filter { channel in channel.rows & read != 0 }.flatMap { channel in
            channel.components.enumerated().filter { _, component in constant(at: component) == nil || isPartial && channel.property == .coverage }.map { lane, _ in
                material_lane(property: channel.property, lane: UInt32(lane), least: 0, most: 0)
            }
        }
    }

    private func components(of property: material_property, _ lanes: Int = 3) -> Range<Int> { library.properties[property]?.components.prefix(lanes) ?? 0..<0 }

    // --- [CONDITIONS]

    private func matters(_ channel: MaterialLibrary.Channel) -> Bool {
        let isStated = channel.components.enumerated().contains { lane, component in constant(at: component) != channel.unformed[lane] }
        return switch channel.property {
        case .coat_height: seen.contains(.covered)
        case .coverage: isCut || isStated
        case let property: reaches(property) && (isStated || library.weights[property]?.isAlways == true)
        }
    }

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
}

extension MaterialDelivery.Condition {
    var sources: (reads: [material_property], weight: material_property?) {
        switch self {
        case .mixed: ([.base, .conductor, .conductor_weight], .conductor)
        case .partClear: ([.transmission], .transmission)
        case .partScattering: ([.subsurface], .subsurface)
        case .covered: ([.height, .coat_height], nil)
        case .varies, .colorVaries, .even, .aboveOne, .tinted, .thin, .deep: ([], nil)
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
        let (reads, weight) = sources
        let isPossible = weight.map { property in found.range(property, lane: 3).lowerBound < 1 && found.range(property, lane: 3).upperBound > 0 } ?? true
        let isAtEnds = self != .mixed && [found.measure.least, found.measure.most].contains(where: holds)
        return switch (isPossible && reads.contains { property in found.varies(property) }, isAtEnds) {
        case (false, _): holds(found.measure.least)
        case (true, true): true
        case (true, false): nil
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
    let url: URL
    let text: Data
    let interchange: Interchange

    init(contentsOf url: URL) throws(RenderingError) {
        text = try [url].withSecurityScope { () throws(RenderingError) in try RenderingError.bridging(as: { .libraryNotFound(url, $0) }) { try Data(contentsOf: url) } }
        try RenderingError.require(!text.isEmpty, .malformed, at: url.path(percentEncoded: false), stating: "The listing is empty")
        interchange = try RenderingError.bridging(
            as: { error in .refused(.init(.malformed, at: url.path(percentEncoded: false), stating: error.localizedDescription)) }, { [text] in try JSONDecoder().decode(Interchange.self, from: text) }
        )
        self.url = url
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [Listing] {
    func merged<Row: Equatable>(_ section: String, _ rows: (Interchange) -> [String: Row]?) throws(RenderingError) -> OrderedDictionary<String, Row> {
        try merged(section, ordered: { listed in (rows(listed) ?? [:]).sorted { one, other in one.key < other.key } })
    }

    private func merged<Row: Equatable>(_ section: String, ordered rows: (Interchange) -> [(key: String, value: Row)]) throws(RenderingError) -> OrderedDictionary<String, Row> {
        let stated = flatMap { listing in rows(listing.interchange).map { name, row in (name: name, row: row, url: listing.url) } }
        let merged = OrderedDictionary(stated.map { row in (row.name, row) }) { first, _ in first }
        try stated.forEach { row throws(RenderingError) in
            let first = merged[row.name] ?? row
            let files = [first.url, row.url].map { url in url.path(percentEncoded: false) }
            try RenderingError.require(first.row == row.row, .repeated, at: "\(section).\(row.name)", stating: "\(files[0]) and \(files[1]) state different values")
        }
        return merged.mapValues(\.row)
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
        func rows(of name: String, within reading: [String]) throws(RenderingError) -> UInt64 {
            let place = "channels.\(reading.last ?? name)"
            let channel = try RenderingError.require(named[name], or: .refused(.init(.unknown, at: place, stating: "\(place) reads \(name), which no channel states")))
            try RenderingError.require(!reading.contains(name), .circular, at: place, stating: "\(place) reads itself")
            return try channel.derived
                ? channel.sources.map { source throws(RenderingError) in try rows(of: source, within: reading + [name]) }.reduce(0, |)
                : 1 << (UInt64(channel.property) / UInt64(SIMD4<Float>.scalarCount))
        }
        let channels = try named.elements.map { name, channel throws(RenderingError) in (name, try MaterialLibrary.Channel(channel, rows: rows(of: name, within: []))) }
        return OrderedDictionary(uniqueKeysWithValues: channels)
    }
}

extension OrderedDictionary<String, MaterialLibrary.Channel> {
    func channel(_ name: String) throws(RenderingError) -> MaterialLibrary.Channel {
        let channel = self[name] ?? values.first { channel in channel.exchange == name }
        return try RenderingError.require(channel, or: .refused(.init(.unknown, at: name, stating: "No listing names the channel \(name)")))
    }

    func settled<Stated: Equatable>(_ rows: [(key: String, value: Stated)], in section: String) throws(RenderingError) -> [material_property: Stated] {
        let named = try rows.map { row throws(RenderingError) in (name: row.key, property: try channel(row.key).property, stated: row.value) }
        let settled = Dictionary(named.map { row in (row.property, row.stated) }) { first, _ in first }
        try named.forEach { row throws(RenderingError) in
            try RenderingError.require(settled[row.property] == row.stated, .repeated, at: "\(section).\(row.name)", stating: "\(section) states different values for \(row.name)")
        }
        return settled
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

extension MaterialLibrary.Channel {
    fileprivate init(_ listed: Interchange.Channel, rows: UInt64) throws(RenderingError) {
        let (least, most) = (listed.least ?? -.greatestFiniteMagnitude, listed.most ?? .greatestFiniteMagnitude)
        let place = "channels.\(listed.name)"
        try RenderingError.require(least <= most, .invalid, at: place, stating: "\(listed.name) lists bounds out of order")
        property = try RenderingError.require(material_property(rawValue: listed.property), or: .refused(.init(.unknown, at: place, stating: "\(listed.name) has no property \(listed.property)")))
        (self.listed, self.rows, limits) = (listed, rows, least...most)
        unformed = SIMD4(listed.unformed.prefix(4) + repeatElement(0, count: 4 - min(4, listed.unformed.count)))
    }

    var isStored: Bool { !listed.derived }
    var isIdentity: Bool { listed.transform == "identity" }
    var isBounded: Bool { limits.lowerBound > -.greatestFiniteMagnitude && limits.upperBound < .greatestFiniteMagnitude }
    var components: Range<Int> { Int(listed.property)..<(Int(listed.property) + listed.lanes) }
}
