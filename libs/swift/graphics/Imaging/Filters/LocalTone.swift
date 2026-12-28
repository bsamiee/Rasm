public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Haze {
    public init(
        removing strength: Float, air: SIMD3<Float> = .one, minimumTransmission: Float = 0.1, airTolerance: Float = 0.25, veilPower: Float = 4, spread: Float = 0.07, selectivity: Float = 1,
        smoothness: Float = 0.1, clipping: Float = .infinity
    ) {
        self.init(
            air: .init(air), strength: strength, minimum_transmission: minimumTransmission, air_tolerance: airTolerance, veil_power: veilPower, spread: spread, selectivity: selectivity,
            smoothness: smoothness, clipping: clipping)
    }
}

extension Local_tone {
    public static let neutral = Self(contrast: .one)

    public init(
        contrast: SIMD2<Float>, lift: SIMD2<Float> = .zero, reach: Float = 2, detail: SIMD2<Float> = .one, edge: Float = 1, noise: Float = 0.02, range: ClosedRange<Float> = -9...6,
        around gray: Float = 0.18, equalization: Tone_equalization = .init(), haze: Haze = .init(), luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) {
        self.init(
            light: .init(luminance), pivot: log2(gray), contrast: contrast, lift: lift, reach: reach, detail: detail, edge: edge, noise: noise, darkest: range.lowerBound,
            brightest: range.upperBound, equalization: equalization, haze: haze)
    }

    public func plan(
        of scene: any MTLTexture, gains: [Detail_gain] = [], area: Float = 0.125, veil: Float? = nil, density: Float = 0, measuresAir: Bool = true,
        from origin: metal_grid_origin = .init(), in whole: metal_grid_origin = .init(), reading measures: [local_tone_role: any MTLTexture] = [:], into picture: any MTLTexture,
        keeping findings: [local_tone_role: any MTLTexture] = [:]
    ) -> Pass.Plan {
        let isGiven = measures[.veil] != nil || measures[.depth] != nil
        return Tone_by_area.plan(
            self, gains: gains, area: area, veil: veil ?? (isGiven ? 0 : 0x1p-6), density: density, measuresAir: measuresAir, origin: origin, whole: whole,
            reading: measures.merging([.scene: scene]) { _, scene in scene }, writing: findings.merging([.picture: picture]) { _, picture in picture })
    }
}

extension Depth_veil {
    public func plan(of distances: any MTLTexture, into veil: any MTLTexture) -> Pass.Plan {
        Tone_by_area.plan(.neutral, gains: [], area: 0, veil: 0, density: density, measuresAir: false, reading: [.depth: distances], writing: [.veil: veil])
    }
}

extension Tone_by_area {
    fileprivate static func plan(
        _ tone: Local_tone, gains: [Detail_gain], area: Float, veil: Float, density: Float, measuresAir: Bool, origin: metal_grid_origin = .init(), whole: metal_grid_origin = .init(),
        reading: [local_tone_role: any MTLTexture], writing: [local_tone_role: any MTLTexture]
    ) -> Pass.Plan {
        Pass.Plan(
            reading: reading.mapValues { texture in .texture(texture) }, writing: writing.mapValues { texture in .texture(texture) }, library: .imaging
        ) { request, storage, size, refusal in
            gains.withUnsafeBufferPointer { gains in
                let settings = unsafe Self(
                    tone: tone, gains: gains.baseAddress, gain_count: gains.count, area: area, veil: veil, density: density, measures_air: measuresAir ? 1 : 0, origin: origin, whole: whole)
                return withUnsafePointer(to: settings) { settings in unsafe imaging_local_tone_plan(settings, request, storage, size, refusal) }
            }
        }
    }
}
