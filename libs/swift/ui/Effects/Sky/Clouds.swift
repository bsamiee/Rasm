public import EffectsLayout
internal import Encoding
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public struct Clouds: Codable, Sendable {
    @safe public struct Deck: Codable, Sendable {
        private enum CodingKeys: CodingKey { case form, path, inks, glow, members, cells, isGeographic }

        private var stated: AuthoredRecord

        public var path: [effect_cloud_station] = []
        public var inks: [effect_cloud_ink] = []
        public var glow: [effect_cloud_ink] = []
        public var members: [FieldMember<effect_cloud_deck>] = unsafe []
        public var cells: Int = 512
        public var isGeographic: Bool = false

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            stated = try DesignParts.of(decoder.userInfo).record(fields.decode(forKey: .form), as: effect_cloud_deck.self)
            path = try fields.decode(forKey: .path, default: path)
            inks = try fields.decode(forKey: .inks, default: inks)
            glow = try fields.decode(forKey: .glow, default: glow)
            unsafe members = try fields.decode(forKey: .members, default: [])
            cells = try fields.decode(forKey: .cells, default: cells)
            isGeographic = try fields.decode(forKey: .isGeographic, default: isGeographic)
        }

        @safe public init(_ form: effect_cloud_deck, along path: [effect_cloud_station] = [], inks: [effect_cloud_ink]? = nil, glow: [effect_cloud_ink]? = nil) {
            let paint = unsafe Self.separated(form)
            (stated, self.path, self.inks, self.glow) = (paint.record, path, inks ?? paint.inks ?? [], glow ?? paint.glow ?? [])
        }

        @safe public var form: effect_cloud_deck {
            get { unsafe stated.stated() }
            set {
                let paint = unsafe Self.separated(newValue)
                (stated, inks, glow) = (paint.record, paint.inks ?? inks, paint.glow ?? glow)
            }
        }

        @unsafe private static func separated(_ form: effect_cloud_deck) -> (record: AuthoredRecord, inks: [effect_cloud_ink]?, glow: [effect_cloud_ink]?) {
            var deck = unsafe form
            func take(_ path: WritableKeyPath<effect_cloud_paint, effect_cloud_ink_rows>) -> [effect_cloud_ink]? {
                let presets = unsafe effect_cloud_deck.presets.lazy.map { preset in unsafe preset.value.paint[keyPath: path] }
                return unsafe form.paint[keyPath: path].preset(in: presets).map { rows in
                    unsafe deck.paint[keyPath: path] = .init()
                    return rows
                }
            }
            let (inks, glow) = unsafe (take(\.inks), take(\.glow))
            return unsafe (AuthoredRecord(deck), inks, glow)
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(stated, forKey: .form)
            try fields.encode(path, forKey: .path)
            try fields.encode(inks, forKey: .inks)
            try fields.encode(glow, forKey: .glow)
            try unsafe fields.encode(members, forKey: .members)
            try fields.encode(cells, forKey: .cells)
            try fields.encode(isGeographic, forKey: .isGeographic)
        }
    }

    private enum CodingKeys: CodingKey { case drawing, decks, textures, lamps }

    private var stated = unsafe AuthoredRecord(effect_cloud_drawing.live)

    public var decks: [Deck]
    public var textures: [FieldPicture] = []
    public var lamps: [shading_light] = []

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        decks = try fields.decode(forKey: .decks)
        let parts = DesignParts.of(decoder.userInfo)
        stated = try fields.decodeIfPresent(JSONValue.self, forKey: .drawing).map { drawing throws(RenderingError) in try parts.record(drawing, as: effect_cloud_drawing.self) } ?? stated
        textures = try fields.decode(forKey: .textures, default: textures)
        lamps = try fields.decode(forKey: .lamps, default: lamps)
    }

    @safe public init(_ decks: [Deck], drawn drawing: effect_cloud_drawing = unsafe .live, reading textures: [FieldPicture] = []) {
        unsafe (self.decks, stated, self.textures) = (decks, AuthoredRecord(drawing), textures)
    }

    @safe public var drawing: effect_cloud_drawing {
        get { unsafe stated.stated() }
        set { stated = unsafe AuthoredRecord(newValue) }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(stated, forKey: .drawing)
        try fields.encode(decks, forKey: .decks)
        try fields.encode(textures, forKey: .textures)
        try fields.encode(lamps, forKey: .lamps)
    }
}

extension Clouds {
    var refusals: [RenderingError.Refusal] { excess + stated.refusals + decks.flatMap(\.refusals) }

    var drivers: EffectDriver {
        let settles = drawing.half_life > 0
        return EffectDriver(decks.map(\.drivers) + [textures.drivers, settles ? .clock : []])
    }

    var authoredColors: [EffectColor] { textures.authoredColors + decks.flatMap(\.authoredColors) }
    var readsContent: Bool { textures.readsContent || decks.contains(where: \.readsContent) }

    private var excess: [RenderingError.Refusal] {
        let crowded: [RenderingError.Refusal?] = [
            .count(decks.count, within: 0...Int(effect_cloud_most_decks), at: "clouds.decks", of: "decks"),
            .count(lamps.count, within: 0...Int(effect_cloud_most_lamps), at: "clouds.lamps", of: "lamps")
        ]
        let long = decks.enumerated().map { index, deck in RenderingError.Refusal.count(deck.path.count, within: 0...Int(effect_cloud_most_stations), at: "clouds.decks[\(index)].path", of: "stations")
        }
        return (crowded + long).compactMap(\.self)
    }

    func admit() throws(RenderingError) {
        try RenderingError.require(none: excess)
        try lamps.enumerated().forEach { index, lamp throws(RenderingError) in try SceneLamp(lamp).requirePortable(at: "clouds.lamps[\(index)]") }
    }

    @unsafe func record(_ rows: [SkyTextures.Followed?], at time: Double, after interval: Double, in arena: RecordArena) -> effect_cloud_drawing {
        let records = unsafe decks.map { deck in unsafe deck.record(in: arena) }
        let follows = unsafe zip(decks, rows).map { deck, row in
            unsafe effect_cloud_following(
                fields: row.map { row in unsafe UnsafeRawPointer(arena.copy(row.record.chain)) }, pictures: row?.first ?? 0, moving: row?.record.isMoving == true ? 1 : 0,
                cells: UInt32(clamping: deck.cells), geographic: deck.isGeographic ? 1 : 0)
        }
        let steps = Int64(exactly: (240 * time).rounded()) ?? 0
        var stated = drawing
        unsafe (stated.decks, stated.following) = (UnsafePointer(arena.list(records)), UnsafePointer(arena.list(follows)))
        unsafe (stated.count, stated.frame, stated.interval) = (UInt32(decks.count), stated.frame &+ UInt32(truncatingIfNeeded: steps), Float(interval))
        unsafe (stated.lamps, stated.lamp_count) = (UnsafePointer(arena.list(lamps)), UInt32(lamps.count))
        return unsafe stated.held
    }
}

extension Clouds.Deck: @unsafe FieldFollower {
    fileprivate var refusals: [RenderingError.Refusal] { stated.refusals }
    fileprivate var authoredColors: [EffectColor] { unsafe members.flatMap { member in unsafe member.part.authoredColors } }

    fileprivate var drivers: EffectDriver {
        let deck = form
        let followed = unsafe EffectDriver(members.map { member in unsafe member.part.drivers })
        let life = unsafe deck.life
        let lives = life.begun != 0 || life.staggered > 0 || life.growing > 0 || life.lasting > 0
        let moves = unsafe deck.wind != .zero || lives || deck.edge.boiling > 0
        let movingNoise = unsafe deck.body == .noise && (imaging_noise_rate(deck.noise.density.noise) > 0 || (deck.noise.density.bend_reach > 0 && imaging_noise_rate(deck.noise.density.bend) > 0))
        return followed.union(moves || movingNoise ? .clock : [])
    }

    fileprivate var readsContent: Bool {
        let followed = unsafe AuthoredRecord(form, members)
        return followed.pictures.readsContent || followed.reads.contains(where: \.readsContent)
    }

    public func formed(by levels: [shading_weather_level], deriving derived: effect_cloud_derived_flags = .all) -> Self {
        let form = form
        var deck = self
        deck.form = levels.withUnsafeBufferPointer { levels in
            unsafe levels.baseAddress.map { first in withUnsafePointer(to: form) { form in unsafe effect_cloud_formed(form, first, levels.count, derived) } } ?? form
        }
        return deck
    }

    @unsafe fileprivate func record(in arena: RecordArena) -> effect_cloud_deck {
        func rows(_ inks: [effect_cloud_ink]) -> effect_cloud_ink_rows { unsafe effect_cloud_ink_rows(first: UnsafePointer(arena.list(inks)), count: UInt32(inks.count), offset: 0) }
        var record = form
        unsafe (record.paint.inks, record.paint.glow) = (rows(inks), rows(glow))
        switch unsafe record.body {
        case .streaks: unsafe record.streaks.path = effect_cloud_station_rows(first: UnsafePointer(arena.list(path)), count: UInt32(path.count), offset: 0)
        case .updrafts, .sheet, .volume, .noise: break
        }
        return unsafe record.held
    }
}

extension effect_cloud_ink_rows: @unsafe FieldRows {}

struct SkyTextures: Sendable {
    struct Followed: Sendable {
        let record: LoweredRecord
        let first: UInt32
    }

    private(set) var bound: [FieldPicture] = []

    init(bound: [FieldPicture]) throws(RenderingError) { _ = try append(bound) }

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

    private mutating func append(_ pictures: [FieldPicture]) throws(RenderingError) -> UInt32 {
        let count = bound.count + pictures.count
        try RenderingError.require(count <= Int(effect_cloud_most_textures), .capacity(count, limit: Int(effect_cloud_most_textures)))
        let first = pictures.isEmpty ? 0 : UInt32(bound.count + 1)
        bound += pictures
        return first
    }
}
