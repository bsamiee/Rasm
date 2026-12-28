public import CoreGraphics
internal import Darwin
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct NoiseField: DrawnEffect {
    @MemberwiseInit(.public) public struct Bend: Equatable, Sendable {
        public var noise: Noise = .init()
        public var reach: CGFloat = 0.05
    }

    @MemberwiseInit(.public) public struct Vortex: Equatable, Sendable {
        public var radius: CGFloat = 0.5
        public var twist: Angle = .degrees(180)
        public var tunnel: CGFloat = 0
        public var arms: Int = 2
        public var turnsPerSecond: Double = 0
    }

    @MemberwiseInit(.public) public struct Sun: Equatable, Sendable {
        public var center: UnitPoint = .center
        public var distance: CGFloat = 1
        public var glow: Float = 2
        public var gathering: Float = 0.76
    }

    @MemberwiseInit(.public) public struct Matter: Equatable, Sendable {
        public var extinction: SIMD3<Float>? = nil
        public var absorption: Float = 1
        public var light: SIMD2<Float> = SIMD2(-1, 1)
        public var shadow: Float = 0
        public var lit: Float = 0
        public var risen: Float = 0
        public var level: Float = 0
        public var bank: Float = 0
        public var lean: Float = 0
        public var sun: Sun? = nil
    }

    public var noise: Noise = .init()
    public var cell: CGSize = CGSize(width: 0.2, height: 0.2)
    public var opacity: CGFloat = 0.5
    public var colors: [LayerColor] = [.stated(.clear), .stated(Color(.sRGBLinear, white: 0.5, opacity: 0.25)), .stated(.white)]
    public var glow: [LayerColor] = []
    public var contrast: CGFloat = 1
    public var threshold: CGFloat = 0.5
    public var angle: Angle = .zero
    public var center: UnitPoint = .center
    public var envelope: CGSize = .zero
    public var bend: Bend? = nil
    public var vortex: Vortex? = nil
    public var matter: Matter = .init()
    public var seed: UInt32 = 0

    public var drivers: EffectDriver {
        let moves = [noise, bend?.noise].lazy.compactMap(\.self).contains { noise in noise.drift != .zero || noise.evolution != 0 }
        return moves || (vortex?.turnsPerSecond ?? 0) != 0 ? .clock : []
    }
    public var authoredColors: Set<Color> { (colors + glow).reduce([]) { held, color in held.union(color.authored) } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let palette = colors.isEmpty ? [.zero, frame.context.resolveLinearSRGB(.primary)] : colors.map { color in color.linear(in: frame.context) }
        let pixels = SIMD2(Float(frame.bounds.size.width), Float(frame.bounds.size.height)) / Float(frame.context.pixelLength)
        let side = max(1, min(pixels.x, pixels.y))
        let (cosine, sine) = (Float(cos(angle.radians)) / side, Float(sin(angle.radians)) / side)
        let middle = SIMD2(Float(center.x), Float(center.y)) * pixels
        let placed = metal_packed_float3x2(rows: (SIMD2(cosine, -sine), SIMD2(sine, cosine) * -1, SIMD2(-(cosine * middle.x) + sine * middle.y, sine * middle.x + cosine * middle.y)))
        let sway = bend?.noise.layout(cell: cell, rise: 0, evolution: 0, time: frame.context.time) ?? .init()
        let light = matter.light == .zero ? .zero : simd_normalize(matter.light) * Float(min(cell.width, cell.height))
        let toward = matter.sun.map { sun in (SIMD2(Float(sun.center.x), Float(sun.center.y)) * pixels - middle, Float(max(sun.distance, 0))) }
        let sun = toward.map { offset, distance in SIMD3(cosine * offset.x - sine * offset.y, -(sine * offset.x) - cosine * offset.y, distance) } ?? .zero
        let turns = frame.context.time * (vortex?.turnsPerSecond ?? 0)
        let paint = imaging_density_transfer(
            colors: .init(), glow: .init(), extinction: .init(matter.extinction ?? SIMD3(repeating: -1)), absorbed: matter.absorption.unit, toward: .init(SIMD3(light, 0)), shadow: matter.shadow,
            lit: matter.lit.unit, risen: matter.risen.unit, level: matter.level, forward: max(matter.sun?.glow ?? 0, 0),
            lean: min(max(matter.sun?.gathering ?? 0, -0.99), 0.99))
        let density = imaging_noise_density(
            noise: noise.layout(cell: cell, rise: 0, evolution: 0, time: frame.context.time), bend: sway,
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: imaging_noise_density.self), lean: SIMD2(matter.lean, 0), bend_reach: Float(bend?.reach ?? 0),
            vortex_radius: Float(max(vortex?.radius ?? 0, 0)), vortex_twist: Float((vortex?.twist.radians ?? 0) / (2 * .pi)), vortex_tunnel: Float(vortex?.tunnel ?? 0),
            vortex_turns: Float(turns - turns.rounded(.down)), vortex_arms: UInt32(min(max(vortex?.arms ?? 1, 1), 64)),
            envelope: .init(SIMD3(envelope.width > 0 ? Float(1 / envelope.width) : 0, envelope.height > 0 ? Float(1 / envelope.height) : 0, 0)), contrast: Float(max(0, contrast)),
            threshold_offset: Float(threshold.unit - 0.5), bank: max(0, matter.bank))
        let record = imaging_density_picture(
            paint: paint, cover: metal_varying_parameters(coverage: .init(), value: Float(opacity.unit), least: 1), matter: density, frame: placed,
            within: metal_packed_float3x2(rows: (SIMD2(side / pixels.x, 0), SIMD2(0, -side / pixels.y), SIMD2(Float(center.x), Float(center.y)))), sun: .init(sun))
        let (ink, shine) = (ColorTable([palette]), ColorTable([glow.map { color in color.linear(in: frame.context) }]))
        return EffectDraw(record, payload: ink.bytes + shine.bytes)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint { internal var unit: Self { Swift.min(Swift.max(self, 0), 1) } }

extension SurfaceEffect where Self == NoiseField {
    public static var noiseField: Self { Self() }

    public static var plasma: Self {
        Self(
            noise: Noise(basis: .magic(depth: 3), distortion: 1, evolution: 1.4), cell: CGSize(width: 1.0 / 6, height: 1.0 / 6), opacity: 0.65, colors: [.theme(\.selection), .theme(\.accent)],
            matter: Matter(absorption: 0))
    }

    public static var plasmaBands: Self {
        Self(
            noise: Noise(basis: .wave(), distortion: 4.14, evolution: 0.064), cell: CGSize(width: 1 / 5.5, height: 1 / 5.5), opacity: 0.75, colors: [.theme(\.canvas), .theme(\.accent)],
            contrast: 3.3, threshold: 0.521, angle: .degrees(45), seed: 15)
    }

    public static var mist: Self {
        let tint = Color(.sRGBLinear, red: 0.88, green: 0.92, blue: 0.97)
        let noise = Noise(octaves: Octaves(detail: 4, roughness: 0.52, lacunarity: 2.05), distortion: 0.15, drift: CGSize(width: 0.044, height: 0), evolution: 0.12)
        return Self(
            noise: noise, cell: CGSize(width: 1.07, height: 0.34), opacity: 1, colors: [.stated(tint.opacity(0)), .stated(tint)], contrast: 1.2, center: UnitPoint(x: 0.5, y: 1),
            bend: Bend(noise: Noise(evolution: 0.12), reach: 0.05), matter: Matter(extinction: SIMD3(repeating: 0.68), shadow: 0.32, bank: 0.62))
    }

    public static var themeBackdrop: Self {
        Self(
            noise: Noise(evolution: 0.35), cell: CGSize(width: 0.43, height: 0.43), opacity: 0.65, colors: [.theme(\.canvas), .mixed(.theme(\.canvas), .theme(\.accent), share: 0.45)],
            center: UnitPoint(x: 0.5, y: 0.35), envelope: CGSize(width: 0.9, height: 0.9), seed: 1)
    }
}
