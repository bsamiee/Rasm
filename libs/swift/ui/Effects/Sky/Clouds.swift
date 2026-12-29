public import EffectsLayout
internal import Encoding
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct HeldRecord<Record: BitwiseCopyable>: Sendable {
    private var bytes: Data

    init(_ record: Record) { bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) } }

    var record: Record {
        get { unsafe bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } }
        set { self = Self(newValue) }
    }
}

struct SkyTextures: Sendable {
    struct Followed: Sendable {
        let record: LoweredRecord
        let first: UInt32
    }

    private(set) var bound: [FieldPicture] = []

    init(bound: [FieldPicture]) throws(RenderingError) { _ = try append(bound) }

    private mutating func append(_ pictures: [FieldPicture]) throws(RenderingError) -> UInt32 {
        let count = bound.count + pictures.count
        try RenderingError.require(count <= Int(effect_cloud_most_textures), .capacity(count, limit: Int(effect_cloud_most_textures)))
        let first = pictures.isEmpty ? 0 : UInt32(bound.count + 1)
        bound += pictures
        return first
    }

    mutating func number(of picture: FieldPicture) throws(RenderingError) -> UInt32 {
        switch bound.firstIndex(of: picture) {
        case .some(let index): UInt32(index + 1)
        case .none: try append([picture])
        }
    }

    mutating func followed<Record: BitwiseCopyable>(_ form: Record, _ members: [FieldMember<Record>], at time: Double) throws(RenderingError) -> Followed? {
        try members.first.map { _ throws(RenderingError) in
            let record = try AuthoredRecord(form, members).lowered(under: FieldConditions(time: time))
            return Followed(record: record, first: try append(record.pictures))
        }
    }
}

@safe public struct Clouds: Codable, Sendable {
    @safe public struct Deck: Codable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case held = "form"
            case path, inks, glow, members, cells, isGeographic
        }

        private var held: HeldRecord<effect_cloud_deck>

        public var path: [effect_cloud_station] = []
        public var inks: [effect_cloud_ink] = []
        public var glow: [effect_cloud_ink] = []
        public var members: [FieldMember<effect_cloud_deck>] = unsafe []
        public var cells: Int = 512
        public var isGeographic: Bool = false

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            unsafe held = try fields.decode(forKey: .held)
            path = try fields.decode(forKey: .path, default: path)
            inks = try fields.decode(forKey: .inks, default: inks)
            glow = try fields.decode(forKey: .glow, default: glow)
            unsafe members = try fields.decode(forKey: .members, default: [])
            cells = try fields.decode(forKey: .cells, default: cells)
            isGeographic = try fields.decode(forKey: .isGeographic, default: isGeographic)
        }

        @safe public var form: effect_cloud_deck {
            get { unsafe held.record }
            set { unsafe held.record = newValue }
        }

        @safe public init(_ form: effect_cloud_deck, along path: [effect_cloud_station] = [], inks: [effect_cloud_ink] = [], glow: [effect_cloud_ink] = []) {
            unsafe (held, self.path, self.inks, self.glow) = (HeldRecord(form), path, inks, glow)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case held = "drawing"
        case decks, textures, lamps
    }

    private var held: HeldRecord<effect_cloud_drawing> = unsafe HeldRecord(.live)

    public var decks: [Deck]
    public var textures: [FieldPicture] = []
    public var lamps: [shading_light] = []

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        decks = try fields.decode(forKey: .decks)
        unsafe held = try fields.decode(forKey: .held, default: held)
        textures = try fields.decode(forKey: .textures, default: textures)
        lamps = try fields.decode(forKey: .lamps, default: lamps)
    }

    @safe public var drawing: effect_cloud_drawing {
        get { unsafe held.record }
        set { unsafe held.record = newValue }
    }

    @safe public init(_ decks: [Deck], drawn drawing: effect_cloud_drawing = unsafe .live, reading textures: [FieldPicture] = []) {
        unsafe (self.decks, held, self.textures) = (decks, HeldRecord(drawing), textures)
    }
}

// --- [DOCUMENTS]

extension HeldRecord: Codable where Record: ListedRecord {
    init(from decoder: any Decoder) throws(any Error) {
        let record = try DesignParts.of(decoder.userInfo).record(JSONValue(from: decoder), as: Record.self)
        self.init(record.stated())
    }

    func encode(to encoder: any Encoder) throws(any Error) { try AuthoredRecord(record).encode(to: encoder) }
}

// --- [DECKS]

extension Clouds.Deck: @unsafe FieldFollower {
    public func formed(by levels: [shading_weather_level], deriving derived: effect_cloud_derived_flags = .all) -> Self {
        let form = unsafe held.record
        var deck = self
        unsafe deck.held.record = levels.withUnsafeBufferPointer { levels in
            unsafe levels.baseAddress.map { first in withUnsafePointer(to: form) { form in unsafe effect_cloud_formed(form, first, levels.count, derived) } } ?? form
        }
        return deck
    }

    fileprivate var refusals: [RenderingError.Refusal] { unsafe held.record.refusals }

    fileprivate var drivers: EffectDriver {
        let deck = unsafe held.record
        let followed = unsafe EffectDriver(members.map { member in unsafe member.part.drivers })
        let moves = unsafe deck.wind != .zero || deck.life.growing > 0 || deck.life.lasting > 0 || deck.edge.boiling > 0
        let movingNoise = unsafe deck.body == .noise && (imaging_noise_rate(deck.noise.density.noise) > 0 || (deck.noise.density.bend_reach > 0 && imaging_noise_rate(deck.noise.density.bend) > 0))
        return followed.union(moves || movingNoise ? .clock : [])
    }

    @unsafe fileprivate func record(in arena: RecordArena) -> effect_cloud_deck {
        func rows(_ inks: [effect_cloud_ink]) -> effect_cloud_ink_rows { unsafe effect_cloud_ink_rows(first: UnsafePointer(arena.list(inks)), count: UInt32(clamping: inks.count), offset: 0) }
        var record = unsafe held.record
        unsafe (record.paint.inks, record.paint.glow) = (rows(inks), rows(glow))
        switch unsafe record.body {
        case .streaks: unsafe record.streaks.path = effect_cloud_station_rows(first: UnsafePointer(arena.list(path)), count: UInt32(clamping: path.count), offset: 0)
        case .updrafts, .sheet, .volume, .noise: ()
        }
        return unsafe record.held
    }
}

// --- [DRAWINGS]

extension Clouds {
    var refusals: [RenderingError.Refusal] { unsafe held.record.refusals + decks.flatMap(\.refusals) }

    var drivers: EffectDriver {
        let settles = unsafe held.record.half_life > 0
        return EffectDriver(decks.map(\.drivers) + [textures.drivers, settles ? .clock : []])
    }

    @unsafe func record(_ rows: [SkyTextures.Followed?], at time: Double, after interval: Double, in arena: RecordArena) -> effect_cloud_drawing {
        let records = unsafe decks.map { deck in unsafe deck.record(in: arena) }
        let follows = unsafe zip(decks, rows).map { deck, row in
            unsafe effect_cloud_following(
                fields: row.map { row in unsafe UnsafeRawPointer(arena.copy(row.record.chain)) }, pictures: row?.first ?? 0, moving: row?.record.isMoving == true ? 1 : 0,
                cells: UInt32(clamping: deck.cells), geographic: deck.isGeographic ? 1 : 0)
        }
        let steps = Int64(exactly: (240 * time).rounded()) ?? 0
        var stated = unsafe held.record
        unsafe (stated.decks, stated.following) = (UnsafePointer(arena.list(records)), UnsafePointer(arena.list(follows)))
        unsafe (stated.count, stated.frame, stated.interval) = (UInt32(clamping: decks.count), stated.frame &+ UInt32(truncatingIfNeeded: steps), Float(interval))
        unsafe (stated.lamps, stated.lamp_count) = (UnsafePointer(arena.list(lamps)), UInt32(clamping: lamps.count))
        return unsafe stated.held
    }
}
