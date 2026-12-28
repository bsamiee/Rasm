internal import Darwin
public import ImagingLayout
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Fog_layer {
    public init(
        view: shading_camera_view, visibilityMeters: Float = 300, startsAtMeters: Float = 10, endsAtMeters: Float = .infinity, density: Float = 1, least: Float = 0, scaleHeightMeters: Float? = nil,
        up: SIMD3<Float> = SIMD3(0, 1, 0), sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0, forward: Float = 0.76, variation: Float = 0, noise: metal_noise_source_parameters? = nil,
        seed: UInt32 = 0
    ) throws(RenderingError) {
        let height = scaleHeightMeters ?? .infinity
        let vertical = (up * up).sum().squareRoot()
        let solar = (sun * sun).sum().squareRoot()
        try RenderingError.require(
            visibilityMeters.isFinite && visibilityMeters > 0 && height > 0 && vertical.isFinite && vertical > 0 && sunGlow.isFinite && sunGlow >= 0 && (sunGlow == 0 || (solar.isFinite && solar > 0))
                && forward > -1 && forward < 1 && density >= 0 && (-1...1).contains(least), .parameters)
        let extent = SIMD2(Float(view.camera.lens.width), Float(view.camera.lens.height))
        let side = max(1, extent.min())
        let frame = metal_packed_float3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, -1 / side), SIMD2(-extent.x, extent.y) / (2 * side)))
        let light = sunGlow > 0 ? sun / solar : .zero
        self.init(
            density: .init(coverage: .init(), value: density, least: least), view: view, noise: noise ?? .field(octaves: 4, roughness: 0.2), frame: frame,
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Fog_layer.self), start: startsAtMeters, extinction: log(20) / visibilityMeters, cutoff: endsAtMeters,
            variation: variation, falloff: 1 / height, up: .init(up / vertical), sun: .init(light), glow: sunGlow, forward: forward)
    }
}
