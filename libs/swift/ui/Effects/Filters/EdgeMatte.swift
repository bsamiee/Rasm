public import CoreGraphics
internal import Imaging
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EdgeMatte: DrawnEffect {
    public var threshold: Float = 0.5
    public var softness: Float = 0.05
    public var foreground: Color? = nil
    public var background: Color = .clear
    public var radius: CGFloat = 1

    public var authoredColors: Set<Color> { Set<Color>.stated(foreground, background) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let texels = radius.isFinite ? Float(max(0, radius)) : 0
        let matte = Threshold_matte(
            at: threshold, softness: softness, foreground: frame.context.perceived(foreground ?? frame.context.themeColor(\.primaryInk)), background: frame.context.perceived(background))
        return EffectDraw(PictureFunction.edges, Edge_matte(matte: matte, reach: texels), reach: .square(texels * Float(frame.context.pixelLength)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == EdgeMatte { public static var edgeMatte: Self { Self() } }
