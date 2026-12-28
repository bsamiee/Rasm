public import Color
public import CoreGraphics
public import EffectsLayout
public import SwiftUI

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

    public static func ants(dash: CGFloat) -> Self {
        var line = effect_layer_line_ants
        line.wave.turns.z = Float(1 / (2 * max(dash, .ulpOfOne)))
        return line
    }

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension [LayerStyle] {
    public static func ants(_ first: Color = .white, _ second: Color = .black, dash: CGFloat = 5, thickness: CGFloat = 1, pointsPerSecond: Double = 18) -> Self {
        [
            .stroke(RegionLine(thickness: thickness), color: first),
            .stroke(RegionLine(.ants(dash: dash), thickness: thickness, cyclesPerSecond: pointsPerSecond / (2 * Double(max(dash, .ulpOfOne)))), color: second)
        ]
    }
}
