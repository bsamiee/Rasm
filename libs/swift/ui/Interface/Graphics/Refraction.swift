public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

@Animatable
private struct RefractionEffect: ViewModifier {
    // --- [ACCESSIBILITY]

    @AnimatableIgnored @Environment(\.motionPreference) private var motionPreference
    @AnimatableIgnored @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AnimatableIgnored @Environment(\.colorSchemeContrast) private var contrast

    // --- [LENS]

    var rect: CGRect
    var cornerRadius: CGFloat
    var strength: CGFloat

    // --- [RENDERING]

    private static let library = ShaderLibrary.bundle(.module)

    func body(content: Content) -> some View {
        let center = SIMD2(Float(rect.midX), Float(rect.midY))
        let extent = SIMD2(Float(rect.size.width / 2), Float(rect.size.height / 2))
        let requestedRadius = Float(cornerRadius)
        let (lens, radius, frost): (SIMD4<Float>, Float, Float) =
            if center.x.isFinite, center.y.isFinite, extent.x.isFinite, extent.y.isFinite,
                extent.x > 0, extent.y > 0, requestedRadius.isFinite, strength.isFinite
            {
                (SIMD4(lowHalf: center, highHalf: extent), min(max(requestedRadius, 0), extent.min()), Float(min(max(strength, 0), 1)))
            } else {
                (.zero, 0, 0)
            }
        let feather: Float = 0.75
        let bend = 0.11 * frost
        let dispersion = 1.2 * frost
        let reach = (lens.highHalf + feather) * bend + max(dispersion, frost)

        content.layerEffect(
            Self.library.refract_layer(
                .float4(lens.x, lens.y, lens.z, lens.w),
                .float(radius),
                .float(feather),
                .float(bend),
                .float(dispersion),
                .float(frost),
            ),
            maxSampleOffset: CGSize(width: CGFloat(reach.x.rounded(.up)), height: CGFloat(reach.y.rounded(.up))),
            isEnabled: frost > 0 && motionPreference == .system && !reduceTransparency && contrast != .increased,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func refraction(in rect: CGRect, cornerRadius: CGFloat, strength: CGFloat = 1) -> some View {
        modifier(RefractionEffect(rect: rect, cornerRadius: cornerRadius, strength: strength))
    }
}
