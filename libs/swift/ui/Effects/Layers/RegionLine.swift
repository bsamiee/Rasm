public import Color
public import CoreGraphics
public import EffectsLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct RegionLine: Equatable, Sendable {
    public var line: effect_layer_line
    public var colors: ColorGradient?
    public var cyclesPerSecond: Double

    public init(_ line: effect_layer_line = .solid, thickness: CGFloat = 1, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0) {
        self.line = line
        self.line.width = line.width * Float(thickness)
        self.colors = colors
        self.cyclesPerSecond = cyclesPerSecond
    }

    internal var drivers: EffectDriver { cyclesPerSecond.isFinite && cyclesPerSecond != 0 && (line.wave.drift != 0 || line.wave.bend != 0) ? .clock : [] }

    private var tones: [SIMD4<Float>] {
        let steps = colors.map { gradient in gradient.stops.count > 1 ? 64 : 0 } ?? 0
        return (0...steps).compactMap { step in colors?.color(at: Double(step) / Double(max(steps, 1)))?.linearRGBA(.displayP3) }
    }

    internal func lowered(in context: EffectContext, after first: Int) -> (line: effect_layer_line, colors: [SIMD4<Float>]) {
        let colors = tones
        let turns = Double(line.phase) + (drivers.isEmpty ? 0 : context.time * cyclesPerSecond)
        var drawn = line
        drawn.phase = Float(turns - turns.rounded(.down))
        drawn.first_color = UInt32(first)
        drawn.color_count = UInt32(colors.count)
        return (drawn, colors)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_layer_line {
    public static let solid = effect_layer_line_solid
    public static let glow = effect_layer_line_glow
    public static let rotating = effect_layer_line_rotating
    public static let aurora = effect_layer_line_aurora
    public static let sheen = effect_layer_line_sheen
    public static let ring = effect_layer_line_ring
    public static let chromatic = effect_layer_line_chromatic
    public static let dashed = effect_layer_line_dashed
    public static let breathing = effect_layer_line_breathing
    public static let brackets = effect_layer_line_brackets
    public static let snap = effect_layer_line_snap
    public static let neon = effect_layer_line_neon
    public static let shimmer = effect_layer_line_shimmer

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}
