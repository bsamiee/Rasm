internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Storm: Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Shelter: Sendable {
        public var depth: FieldPicture
        public var camera: Camera
    }

    @Init(label: "_") public var spells: [shading_weather_spell]
    public var shelter: Shelter? = nil
}

extension Storm {
    public init(_ storm: shading_weather_storm, shelter: Shelter? = nil) throws(RenderingError) {
        try RenderingError.require(none: Self.excess(of: Int(storm.count)))
        self.init(withUnsafeBytes(of: storm.spells) { rows in unsafe Array(rows.bindMemory(to: shading_weather_spell.self).prefix(Int(storm.count))) }, shelter: shelter)
    }

    public init(raining millimetersPerHour: Float, wind: SIMD3<Float>, as spell: shading_weather_spell = .shower, shelter: Shelter? = nil) {
        var falling = spell
        (falling.fall.rate, falling.wind.velocity) = (millimetersPerHour, packed_float3(wind))
        self.init([falling], shelter: shelter)
    }

    public init(in climate: shading_climate, season: Float = 0, north: Float = 0, seed: UInt32 = 0, shelter: Shelter? = nil) {
        self.init([climate.storm(season: season, north: north, seed: seed)], shelter: shelter)
    }

    private static func excess(of count: Int) -> RenderingError.Refusal? { .count(count, within: 0...Int(shading_weather_most_spells), at: "spells") }

    var refusals: [RenderingError.Refusal] {
        let rows = spells.enumerated().flatMap { index, spell in spell.refusals.map { refusal in refusal.within("spells[\(index)]") } }
        return [Self.excess(of: spells.count)].compactMap(\.self) + rows
    }

    var drivers: EffectDriver { shelter?.depth.drivers ?? [] }

    func admit() throws(RenderingError) { try RenderingError.require(none: Self.excess(of: spells.count)) }

    func record(raining share: Double = 1) throws(RenderingError) -> shading_weather_storm {
        try admit()
        let falling = spells.map { spell in
            var falling = spell
            falling.fall.rate *= Float(share)
            return falling
        }
        var storm = shading_weather_storm()
        storm.count = falling.laid(in: &storm.spells)
        return storm
    }

    func sheltered(by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (depth: (any MTLTexture)?, view: shading_camera_view) {
        let depth = try graph.texture(of: shelter?.depth.holding(.data), over: textures, in: frame)
        switch (shelter, depth) {
        case (let shelter?, let depth?): return (depth, try shelter.camera.measured(from: .zero).view(of: depth))
        case (nil, _), (_, nil): return (nil, shading_camera_view())
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element: BitwiseCopyable {
    func laid<Rows>(in held: inout Rows) -> UInt32 {
        Swift.withUnsafeMutableBytes(of: &held) { held in withUnsafeBytes { rows in unsafe held.copyMemory(from: rows) } }
        return UInt32(count)
    }
}
