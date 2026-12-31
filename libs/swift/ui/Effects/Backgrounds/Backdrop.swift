public import EffectsLayout
internal import Encoding
public import Rendering
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol BackdropRecord: NativeRecord, Sendable { func shown(after cycles: Double, colors: Int) -> Self }

@DefaultedCodable @dynamicMemberLookup public struct Backdrop<Record: BackdropRecord & BitwiseCopyable>: BackgroundEffect {
    public var record: Record
    public var colors: [EffectColor]
    public var cyclesPerSecond: Double = 0

    public init(_ record: Record, colors: [EffectColor], cyclesPerSecond: Double = 0) { (self.record, self.colors, self.cyclesPerSecond) = (record, colors, cyclesPerSecond) }

    public subscript<Value>(dynamicMember member: WritableKeyPath<Record, Value>) -> Value {
        get { record[keyPath: member] }
        set { record[keyPath: member] = newValue }
    }

    public var drivers: EffectDriver { cyclesPerSecond != 0 ? .clock : [] }
    public var authoredColors: [EffectColor] { colors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let most = Int(effect_background_most_colors)
        let palette = colors.prefix(most).map { color in color.resolved(in: frame.context) }
        let cycles = cyclesPerSecond.isFinite ? frame.context.time * cyclesPerSecond : 0
        return EffectDraw(
            record.shown(after: cycles, colors: max(palette.count, 1)), palette: palette + repeatElement(.init(sRGB: .zero), count: max(3 - palette.count, 0)),
            refusal: RenderingError.Refusal.count(colors.count, within: 0...most, at: "colors").map(RenderingError.refused))
    }
}

// --- [MOTION]

extension BackdropRecord {
    fileprivate func setting<Value>(_ member: WritableKeyPath<Self, Value>, to value: Value) -> Self {
        var record = self
        record[keyPath: member] = value
        return record
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_background_studio: BackdropRecord { public func shown(after _: Double, colors _: Int) -> Self { self } }

extension effect_background_curtains: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.phase, to: Float(simd_fract(cycles + Double(phase)))) } }

extension effect_background_strands: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.phase, to: Float(simd_fract(cycles + Double(phase)))) } }

extension effect_background_ridges: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.travel, to: Float(Double(travel) + cycles)) } }

extension effect_background_silk: BackdropRecord {
    public func shown(after cycles: Double, colors count: Int) -> Self { setting(\.phase, to: Float(simd_fract(cycles + Double(phase)))).setting(\.colors, to: UInt32(count)) }
}

// --- [LOOKS]

extension SurfaceEffect where Self == Backdrop<effect_background_studio> { public static var studioSweep: Self { Self(.sweep, colors: [.stated(.gray), .white.opacity(0.9)]) } }

extension SurfaceEffect where Self == Backdrop<effect_background_curtains> {
    public static var aurora: Self { Self(.aurora, colors: [.black, .stated(.mint), .stated(.indigo)], cyclesPerSecond: 0.038) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_strands> {
    public static var lightThreads: Self { Self(.threads, colors: [.black, .stated(.teal), .stated(.mint)], cyclesPerSecond: 0.056) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_ridges> {
    public static var layeredRidges: Self { Self(.mountains, colors: [.stated(.blue).opacity(0.8), .stated(.indigo)], cyclesPerSecond: 0.025) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_silk> {
    public static var silk: Self { Self(.satin, colors: [.stated(.indigo).opacity(0.8), .stated(.blue).opacity(0.92)], cyclesPerSecond: 0.025) }

    public static var foldedColor: Self { Self(.foldedColor, colors: [.stated(.indigo).opacity(0.8), .stated(.blue).opacity(0.92)], cyclesPerSecond: 0.025) }
}
