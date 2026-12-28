public import CoreGraphics
internal import ImagingLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PointGlare: DrawnEffect {
    public var radius: CGFloat = 120
    public var position: LayerPosition = .pointer()
    public var intensity: CGFloat = 0.6
    public var arms: Int = 6
    public var sharpness: Float = 18
    public var core: Float = 1 / 6
    public var star: Float = 0.6
    public var tint: Color? = nil

    public var drivers: EffectDriver { position.drivers }
    public var authoredColors: Set<Color> { .stated(tint) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = Float(max(1, frame.bounds.size.shortSide))
        let color = frame.context.resolveLinearSRGB(tint ?? .white)
        let place = position.point(in: frame.bounds.size, following: frame.context.interaction)
        let size = (radius.isFinite ? Float(max(radius, 0)) : 0) / side
        let middle = max(core, 0.001) * size
        var spikes = imaging_flare_element(.star, light: SIMD3(repeating: max(star, 0)), size: size)
        (spikes.spikes, spikes.sharpness, spikes.falloff) = (UInt32(max(arms, 0)), max(sharpness, 0), 2)
        let lamp = imaging_lamp(
            at: UnitPoint(x: place.x / max(frame.bounds.width, 1), y: place.y / max(frame.bounds.height, 1)), in: frame.bounds.size,
            light: SIMD3(color.x, color.y, color.z) * color.w * (intensity.isFinite ? Float(max(intensity, 0)) : 0), radius: 0.25 * middle)
        return EffectDraw(lamp: lamp, through: Lens_pupil(), elements: [imaging_flare_element(.glow, light: .one, size: middle)] + (arms > 0 ? [spikes] : []))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PointGlare { public static var pointGlare: Self { Self() } }
