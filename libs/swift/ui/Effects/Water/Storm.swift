internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Storm {
    public init(_ storm: shading_weather_storm, shelter: Shelter? = nil) {
        let spells = withUnsafeBytes(of: storm.spells) { rows in unsafe Array(rows.bindMemory(to: shading_weather_spell.self).prefix(Int(storm.count))) }
        self.init(spells, shelter: shelter)
    }

    public init(raining millimetersPerHour: Float, wind: SIMD3<Float>, as spell: shading_weather_spell = .shower, shelter: Shelter? = nil) {
        var falling = spell
        (falling.fall.rate, falling.wind.velocity) = (millimetersPerHour, packed_float3(wind))
        self.init([falling], shelter: shelter)
    }

    public init(in climate: shading_climate, season: Float = 0, north: Float = 0, seed: UInt32 = 0, shelter: Shelter? = nil) {
        self.init([climate.storm(season: season, north: north, seed: seed)], shelter: shelter)
    }

    public init(in climate: shading_climate, season: Float = 0, north: Float = 0, seed: UInt32 = 0, shelter: Shelter? = nil) {
        self.init([climate.storm(season: season, north: north, seed: seed)], shelter: shelter)
    }

    internal var drivers: EffectDriver { shelter?.depth.drivers ?? [] }

    internal func record(raining share: Double = 1) -> shading_weather_storm {
        let falling = spells.map { spell in
            var falling = spell
            falling.fall.rate *= Float(share)
            return falling
        }
        var storm = shading_weather_storm()
        storm.count = UInt32(clamping: falling.count)
        withUnsafeMutableBytes(of: &storm.spells) { held in
            falling.withUnsafeBytes { stated in unsafe held.copyMemory(from: UnsafeRawBufferPointer(rebasing: stated.prefix(held.count))) }
        }
        return storm
    }

    internal func sheltered(
        by textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (depth: (any MTLTexture)?, view: shading_camera_view) {
        let depth = try graph.texture(of: shelter?.depth.holding(.data), over: textures, in: frame)
        switch (shelter, depth) {
        case (let shelter?, let depth?): return (depth, try shelter.camera.placed(width: depth.width, height: depth.height))
        case (nil, _), (_, nil): return (nil, shading_camera_view())
        }
    }
}
