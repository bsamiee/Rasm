public import CoreGraphics
internal import Darwin
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct NoiseField: ColorEffect {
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
    public var colors: [Color] = [.clear, Color(.sRGBLinear, white: 0.5, opacity: 0.25), .white]
    public var glow: [Color] = []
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
    public var authoredColors: Set<Color> { Set(colors + glow) }

    public func drawing(in frame: EffectFrame) -> ColorDrawing {
        let palette = colors.isEmpty ? [.zero, frame.context.resolveLinearSRGB(.primary)] : colors.map(frame.context.resolveLinearSRGB)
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
            paint: paint, cover: metal_varying_parameters(coverage: .init(), value: 1, least: 1), matter: density, frame: placed,
            within: metal_packed_float3x2(rows: (SIMD2(side / pixels.x, 0), SIMD2(0, -side / pixels.y), SIMD2(Float(center.x), Float(center.y)))), sun: .init(sun))
        let (ink, shine) = (ColorDrawing.Table([palette]), ColorDrawing.Table([glow.map(frame.context.resolveLinearSRGB)]))
        let step = ColorDrawing.Step(record, tables: [ink, shine]) { [isLit = !glow.isEmpty] device throws(RenderingError) in
            .density(record, colors: try EffectLibrary.table(ink, on: device), glow: isLit ? try EffectLibrary.table(shine, on: device) : nil)
        }
        return ColorDrawing("imaging_density_step", in: .linear, share: Float(opacity.unit), steps: [step])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint { internal var unit: Self { Swift.min(Swift.max(self, 0), 1) } }

extension SurfaceEffect where Self == NoiseField { public static var noiseField: Self { Self() } }
