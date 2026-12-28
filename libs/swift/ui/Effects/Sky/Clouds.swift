public import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct Clouds: Sendable {
    private struct Held<Record: BitwiseCopyable>: Sendable {
        private var bytes: Data

        init(_ record: Record) { bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) } }

        var record: Record {
            get { bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } }
            set { self = Self(newValue) }
        }
    }

    public struct Deck: Sendable {
        private var held: Held<effect_cloud_deck>

        public var path: [effect_cloud_station]
        public var inks: [effect_cloud_ink]
        public var glow: [effect_cloud_ink]
        public var follows: [FieldMember<effect_cloud_deck>] = []
        public var cells: Int = 512

        @safe public var form: effect_cloud_deck {
            get { held.record }
            set { held.record = newValue }
        }

        @safe public init(_ form: effect_cloud_deck, along path: [effect_cloud_station] = [], inks: [effect_cloud_ink] = [], glow: [effect_cloud_ink] = []) {
            (held, self.path, self.inks, self.glow) = (Held(form), path, inks, glow)
        }
    }

    internal struct Bound: Sendable {
        fileprivate var rows: [(record: LoweredRecord, numbers: [UInt32])?] = []
        fileprivate(set) var textures: [any MTLTexture]
    }

    private var held: Held<effect_cloud_drawing>

    public var decks: [Deck]
    public var textures: [any MTLTexture]

    @safe public var drawing: effect_cloud_drawing {
        get { held.record }
        set { held.record = newValue }
    }

    @safe public init(_ decks: [Deck], drawn drawing: effect_cloud_drawing = unsafe .live, reading textures: [any MTLTexture] = []) { (self.decks, held, self.textures) = (decks, Held(drawing), textures) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECKS]

extension Clouds.Deck {
    public func following(_ member: KeyPath<effect_cloud_deck, Float>, _ following: Following) -> Self {
        var deck = self
        deck.follows.append(.varying(member, following: following))
        return deck
    }

    public func formed(by levels: [shading_weather_level], deriving derived: effect_cloud_derived_flags = .all) -> Self {
        var deck = self
        deck.form = unsafe levels.withUnsafeBufferPointer { levels in
            unsafe levels.baseAddress.map { first in
                unsafe withUnsafePointer(to: form) { form in unsafe effect_cloud_formed(form, first, levels.count, derived) }
            } ?? form
        }
        return deck
    }

    fileprivate var isMoving: Bool { unsafe form.wind != .zero || form.life.growing > 0 || form.life.lasting > 0 || form.edge.boiling > 0 }

    @unsafe fileprivate func record(in arena: RecordArena) -> effect_cloud_deck {
        func rows(_ inks: [effect_cloud_ink]) -> effect_cloud_ink_rows {
            unsafe effect_cloud_ink_rows(first: arena.list(inks).map { first in unsafe UnsafePointer(first) }, count: UInt32(clamping: inks.count), offset: 0)
        }
        var record = unsafe form
        unsafe (record.paint.inks, record.paint.glow) = (rows(inks), rows(glow))
        switch unsafe form.body {
        case .streaks:
            unsafe record.streaks.path = effect_cloud_station_rows(first: arena.list(path).map { first in unsafe UnsafePointer(first) }, count: UInt32(clamping: path.count), offset: 0)
        case .updrafts, .sheet, .volume, .noise: ()
        }
        return unsafe record
    }
}

// --- [DRAWINGS]

extension Clouds {
    internal var isMoving: Bool { unsafe drawing.half_life > 0 || decks.contains(where: \.isMoving) }

    internal func bound(at time: Double, on device: (any MTLDevice)?) throws(RenderingError) -> Bound {
        let bound = try decks.reduce(Bound(textures: textures)) { held, deck throws(RenderingError) in
            var next = held
            switch (deck.follows.isEmpty, device) {
            case (true, _): next.rows.append(nil)
            case (false, nil): throw .unmet(.requiredInput)
            case (false, let device?):
                let record = try Result { () throws(FieldRefusal) in try AuthoredRecord(deck.form, deck.follows).lowered(under: FieldConditions(time: time)) }.mapError { refusal in
                    RenderingError(refusal)
                }.get()
                let pictures = try record.pictures.map { picture throws(RenderingError) in
                    try RenderingError.require(picture.region == nil, .region)
                    return try picture.texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
                }
                next.rows.append((record, pictures.indices.map { index in UInt32(held.textures.count + index + 1) }))
                next.textures += pictures
            }
            return next
        }
        try RenderingError.require(bound.textures.count <= Int(effect_cloud_most_textures), .capacity(bound.textures.count, limit: Int(effect_cloud_most_textures)))
        return bound
    }

    @unsafe internal func withDrawing<Answer>(_ bound: Bound, at time: Double, _ read: (UnsafePointer<effect_cloud_drawing>) -> Answer) -> Answer {
        let arena = RecordArena()
        let records = unsafe decks.map { deck in unsafe deck.record(in: arena) }
        let follows = unsafe zip(decks, bound.rows).map { deck, row in
            unsafe row.map { row in
                unsafe effect_cloud_following(
                    chain: UnsafeRawPointer(arena.copy(row.record.chain)), bytes: UInt64(row.record.chain.count), pictures: arena.list(row.numbers).map { first in unsafe UnsafePointer(first) },
                    picture_count: UInt32(row.numbers.count), moving: row.record.isMoving ? 1 : 0, cells: UInt32(clamping: deck.cells))
            } ?? effect_cloud_following()
        }
        let steps = Int64(exactly: (240 * time).rounded()) ?? 0
        var stated = unsafe drawing
        unsafe (stated.decks, stated.following) = (arena.list(records).map { first in unsafe UnsafePointer(first) }, arena.list(follows).map { first in unsafe UnsafePointer(first) })
        unsafe (stated.count, stated.frame) = (UInt32(clamping: decks.count), stated.frame &+ UInt32(truncatingIfNeeded: steps))
        return unsafe withExtendedLifetime(arena) { unsafe withUnsafePointer(to: stated, read) }
    }
}
