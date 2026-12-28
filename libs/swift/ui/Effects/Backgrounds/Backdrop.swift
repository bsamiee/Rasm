public import EffectsLayout
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol BackdropRecord: BitwiseCopyable, Sendable { func shown(after cycles: Double, colors: Int) -> Self }

@dynamicMemberLookup public struct Backdrop<Record: BackdropRecord>: BackgroundEffect {
    public var record: Record
    public var colors: [LayerColor]
    public var cyclesPerSecond: Double

    public init(_ record: Record, colors: [LayerColor], cyclesPerSecond: Double = 0) { (self.record, self.colors, self.cyclesPerSecond) = (record, colors, cyclesPerSecond) }

    public subscript<Value>(dynamicMember member: WritableKeyPath<Record, Value>) -> Value {
        get { record[keyPath: member] }
        set { record[keyPath: member] = newValue }
    }

    public var drivers: EffectDriver { cyclesPerSecond != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { colors.reduce([]) { held, color in held.union(color.authored) } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let palette = colors.prefix(Int(effect_background_most_colors)).map { color in color.stored(in: frame.context) }
        let cycles = cyclesPerSecond.isFinite ? frame.context.time * cyclesPerSecond : 0
        return EffectDraw(record.shown(after: cycles, colors: max(palette.count, 1)), colors: palette + repeatElement(.zero, count: max(3 - palette.count, 0)))
    }

    public static func == (left: Self, right: Self) -> Bool { left.colors == right.colors && left.cyclesPerSecond == right.cyclesPerSecond && identical(left.record, right.record) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTION]

extension BackdropRecord {
    fileprivate func setting<Value>(_ member: WritableKeyPath<Self, Value>, to value: Value) -> Self {
        var record = self
        record[keyPath: member] = value
        return record
    }
}

extension Double { fileprivate var turn: Float { Float(self - rounded(.down)) } }

extension effect_background_studio: BackdropRecord { public func shown(after _: Double, colors _: Int) -> Self { self } }

extension effect_background_curtains: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.phase, to: (cycles + Double(phase)).turn) } }

extension effect_background_strands: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.phase, to: (cycles + Double(phase)).turn) } }

extension effect_background_ridges: BackdropRecord { public func shown(after cycles: Double, colors _: Int) -> Self { setting(\.travel, to: travel + Float(cycles)) } }

extension effect_background_silk: BackdropRecord {
    public func shown(after cycles: Double, colors count: Int) -> Self { setting(\.phase, to: (cycles + Double(phase)).turn).setting(\.colors, to: UInt32(count)) }
}

// --- [LOOKS]

extension SurfaceEffect where Self == Backdrop<effect_background_studio> {
    public static var studioSweep: Self { Self(.sweep, colors: [.stated(.gray), .stated(.white.opacity(0.9))]) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_curtains> {
    public static var aurora: Self { Self(.aurora, colors: [.stated(.black), .stated(.mint), .stated(.indigo)], cyclesPerSecond: 0.038) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_strands> {
    public static var lightThreads: Self { Self(.threads, colors: [.stated(.black), .stated(.teal), .stated(.mint)], cyclesPerSecond: 0.056) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_ridges> {
    public static var layeredRidges: Self { Self(.mountains, colors: [.stated(.blue.opacity(0.8)), .stated(.indigo)], cyclesPerSecond: 0.025) }
}

extension SurfaceEffect where Self == Backdrop<effect_background_silk> {
    public static var silk: Self { Self(.satin, colors: [.stated(.indigo.opacity(0.8)), .stated(.blue.opacity(0.92))], cyclesPerSecond: 0.025) }

    public static var foldedColor: Self { Self(.foldedColor, colors: [.stated(.indigo.opacity(0.8)), .stated(.blue.opacity(0.92))], cyclesPerSecond: 0.025) }
}
