internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Storm: Sendable {
    @MemberwiseInit(.public) public struct Shelter: Sendable {
        public var depth: any MTLTexture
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

    internal func shelterView() throws(RenderingError) -> shading_camera_view {
        try shelter.map { shelter throws(RenderingError) in try shelter.camera.placed(width: shelter.depth.width, height: shelter.depth.height) } ?? shading_camera_view()
    }
}
