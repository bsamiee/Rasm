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
        self.init(unsafe RecordLayout.read(storm.spells, count: Int(storm.count), as: shading_weather_spell.self), shelter: shelter)
    }

    public init(raining millimetersPerHour: Float, wind: SIMD3<Float>, as spell: shading_weather_spell = .shower, shelter: Shelter? = nil) {
        var falling = spell
        (falling.fall.rate, falling.wind.velocity) = (millimetersPerHour, packed_float3(wind))
        self.init([falling], shelter: shelter)
    }

    public init(in climate: shading_climate, season: Float = 0, north: Float = 0, seed: UInt32 = 0, shelter: Shelter? = nil) {
        self.init([climate.storm(season: season, north: north, seed: seed)], shelter: shelter)
    }

    var refusals: [RenderingError.Refusal] {
        let rows = spells.enumerated().flatMap { index, spell in spell.refusals.map { refusal in refusal.within("spells[\(index)]") } }
        return [Self.excess(of: spells.count)].compactMap(\.self) + rows
    }

    var drivers: EffectDriver { shelter?.depth.drivers ?? [] }
    var authoredColors: [EffectColor] { shelter?.depth.authoredColors ?? [] }

    func record(raining share: Double = 1) throws(RenderingError) -> shading_weather_storm {
        try RenderingError.require(none: Self.excess(of: spells.count))
        let falling =
            share == 1
            ? spells
            : spells.map { spell in
                var falling = spell
                falling.fall.rate *= Float(share)
                return falling
            }
        var storm = shading_weather_storm()
        storm.count = try unsafe RecordLayout.copying(falling.span, into: &storm.spells)
        return storm
    }

    func sheltered(by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (depth: (any MTLTexture)?, view: shading_camera_view) {
        try shelter.map { shelter throws(RenderingError) -> (depth: (any MTLTexture)?, view: shading_camera_view) in
            let depth = try graph.opened(shelter.depth.holding(.data), over: textures, in: frame)
            return (depth, try shelter.camera.measured(from: .zero).view(of: depth))
        } ?? (nil, shading_camera_view())
    }

    private static func excess(of count: Int) -> RenderingError.Refusal? { .count(count, within: 0...Int(shading_weather_most_spells), at: "spells") }
}
