internal import Darwin
public import Effects
internal import ParametersLayout
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = cycles.isNaN ? 12 : min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = softness.isNaN ? 0.12 : min(max(softness, 0), 0.25)
        let last = Int(2 * turns)
        let stops = (0..<(2 * (2 * last + 1))).map { index in
            let (edge, leading) = (last - index / 2, index.isMultiple(of: 2))
            let phase = Float(edge) / 2 + (leading ? fade : -fade)
            let height: Float = min(max(phase / turns, -1), 1)
            return Stop(share: acos(height) / .pi, color: edge.isMultiple(of: 2) == leading ? dark : light)
        }
        return Self(scale: shading_value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}
