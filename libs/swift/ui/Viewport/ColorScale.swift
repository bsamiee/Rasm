internal import Darwin
public import Effects
internal import ParametersLayout
internal import ShadingLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = cycles.isNaN ? 12 : min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = softness.isNaN ? 0.12 : min(max(softness, 0), 0.25)
        let last = Int(2 * turns)
        let stops = (-last...last).reversed().flatMap { edge -> [Stop] in
            let middle = Float(edge) / 2
            let sides: [(phase: Float, stripe: Int)] = [(middle + fade, edge), (middle - fade, edge - 1)]
            return sides.map { side in
                let height: Float = min(max(side.phase / turns, -1), 1)
                return Stop(share: acos(height) / .pi, color: side.stripe.isMultiple(of: 2) ? dark : light)
            }
        }
        return Self(scale: shading_value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}
