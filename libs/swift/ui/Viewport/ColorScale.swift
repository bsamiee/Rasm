internal import Darwin
public import Effects
internal import ParametersLayout
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, phase: Float = 0, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = cycles.isNaN ? 12 : min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = softness.isNaN ? 0.12 : min(max(softness, 0), 0.25)
        let offset = phase.isFinite ? phase.remainder(dividingBy: 1) : 0
        let reach = turns + fade
        let edges = -Int(2 * (reach + offset))...Int(2 * (reach - offset))
        let stops = (0..<(2 * edges.count)).map { index in
            let (edge, leading) = (edges.upperBound - index / 2, index.isMultiple(of: 2))
            let position = Float(edge) / 2 + (leading ? fade : -fade) + offset
            let height: Float = min(max(position / turns, -1), 1)
            return Stop(share: acos(height) / .pi, color: edge.isMultiple(of: 2) == leading ? dark : light)
        }
        return Self(scale: shading_value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}
