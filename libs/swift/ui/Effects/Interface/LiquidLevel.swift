internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
public import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LiquidLevel: DrawnEffect {
    public enum Depth: String, Codable, Equatable, Sendable {
        case flat
        case round
    }

    public var level: CGFloat
    public var outline: LayerOutline = .rounded()
    public var depth: Depth = .flat
    public var tilt: Angle = .zero
    public var sway: Angle = .zero
    public var colors: [EffectColor] = [.stated(.cyan), .stated(.blue)]
    public var rim: EffectColor = .white.opacity(0.55)
    public var rimWidth: EffectLength = 1
    public var amplitude: EffectLength = EffectLength(points: 1, share: 0.02)
    public var wavelength: EffectLength = .share(0.6)
    public var ripple: EffectLength = .share(0.36)
    public var gravity: Double = 900
    public var wavesPerSecond: SIMD2<Double>? = nil
    public var backWavesPerSecond: SIMD2<Double>? = nil
    public var backWave: SIMD2<Float> = SIMD2(0.85, 0.42)
    public var phase: Double? = nil
    public var meniscus: EffectLength = 2
    public var noise: CGFloat = 0.16
    public var crest: CGFloat = 0.4
    public var seed: UInt32 = 0

    private var stirs: Bool { phase == nil && level > 0 && level < 1 && amplitude != .zero && (wavesPerSecond != .zero || (backWavesPerSecond ?? .zero) != .zero) }

    public var drivers: EffectDriver { outline.drivers.union(stirs ? .clock : []) }
    public var authoredColors: [EffectColor] { colors + [rim] }

    public func draw(in frame: EffectFrame) -> EffectDraw { level > 0 && !colors.isEmpty ? filled(in: frame) : .unchanged }

    private func filled(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let (isStill, isIncreased) = (frame.budget.prefersTransitionCrossfade, context.contrast == .increased)
        let edge = outline.edge(in: frame)
        let (pixel, lean) = (Double(context.pixelLength), tilt.radians + (isStill ? 0 : sway.radians))
        let lengths = SIMD2(max(frame.points(wavelength), pixel), max(frame.points(ripple), pixel))
        let falling = (max(gravity, 0) / (2 * Double.pi * lengths)).squareRoot()
        let rates = wavesPerSecond ?? SIMD2(falling.x, -falling.y)
        let turned = { (rate: SIMD2<Double>) in
            let turns = rate * (phase ?? context.time)
            return SIMD2<Float>(turns - turns.rounded(.down))
        }
        let line = rim.sRGB(in: context)
        let palette = colors.map { color in
            let light = color.displayP3(in: context)
            return SIMD4(light.x, light.y, light.z, context.reduceTransparency && light.w > 0 ? 1 : light.w)
        }
        var record = effect_level()
        record.surface = Capacity(of: edge.silhouette(over: frame.bounds.size), isRound: depth == .round).surface(holding: min(max(Double(level), 0), 1), falling: SIMD2(sin(lean), cos(lean)))
        record.rim = isIncreased && line.w > 0 ? SIMD4(line.x, line.y, line.z, 1) : line
        record.width = Float(max(frame.points(rimWidth), (isIncreased ? 2 : 1) * pixel))
        (record.lengths, record.phase) = (SIMD2<Float>(lengths), turned(rates))
        (record.back_phase, record.back) = (turned(backWavesPerSecond ?? -0.72 * rates), backWave)
        (record.amplitude, record.meniscus) = (isStill ? 0 : Float(frame.points(amplitude)), Float(frame.points(meniscus)))
        (record.noise, record.crest, record.seed, record.colors) = (Float(noise), Float(crest), seed, UInt32(palette.count))
        (record.source, record.flow, record.regions) = (edge.source, Float(edge.flow), UInt32(edge.regions.count))
        return EffectDraw(record, payload: edge.rows(), colors: palette, picture: edge.picture)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTION]

extension LiquidLevel {
    public func lean(under acceleration: CGVector) -> Angle { .radians(atan2(-acceleration.dx, gravity - acceleration.dy)) }

    public func sloshing(in size: CGSize, damping: Double = 0.06) -> SecondOrderDynamics? {
        let wave = Double.pi / Double(size.width)
        return SecondOrderDynamics(frequency: (gravity * wave * tanh(wave * Double(level * size.height))).squareRoot() / (2 * .pi), damping: damping)
    }
}

// --- [VESSELS]

extension Capacity {
    private static let steps = 1 << 14

    fileprivate func surface(holding share: Double, falling down: SIMD2<Double>) -> effect_level_surface {
        let across = SIMD2(down.y, -down.x)
        let (reach, breadth) = (simd_dot(abs(down), size) / 2, simd_dot(abs(across), size) / 2)
        let fallen = cells.map { cell in simd_dot(cell.place, down) }
        return fallen.minAndMax().map { ends in
            let (top, foot) = (ends.min - reach, ends.max + reach)
            func filled(_ cell: Double, above height: Double) -> Double { min(max((cell + reach - height) / (2 * reach), 0), 1) }
            let volume = { (height: Double) -> Double in zip(cells, fallen).reduce(0) { held, cell in held + cell.0.amount * filled(cell.1, above: height) } }
            let place = { (step: Int) in top + (foot - top) * Double(step) / Double(Self.steps) }
            let wanted = share * volume(top)
            let height = place((0..<Self.steps).partitioningIndex { step in volume(place(step)) <= wanted })
            let met = zip(cells, fallen).lazy.filter { cell in abs(cell.1 - height) <= reach }.map { cell in simd_dot(cell.0.place, across) }.minAndMax()
            let walls = met.map { walls in SIMD2(walls.min - breadth, walls.max + breadth) } ?? .zero
            return effect_level_surface(down: SIMD2<Float>(down), height: Float(height), top: Float(top), foot: Float(foot), ends: SIMD2<Float>(walls))
        } ?? effect_level_surface()
    }
}
