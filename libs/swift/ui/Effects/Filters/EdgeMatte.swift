public import CoreGraphics
internal import Encoding
internal import Imaging
internal import ImagingLayout
public import Interface
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct EdgeMatte: DrawnEffect {
    public var threshold: Float = 0.5
    public var softness: Float = 0.05
    public var foreground: EffectColor = .theme(\.primaryInk)
    public var background: EffectColor = .clear
    public var radius: CGFloat = 1

    public var authoredColors: [EffectColor] { [foreground, background] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let matte = imaging_threshold_matte(at: threshold, softness: softness, foreground: frame.context.perceived(foreground), background: frame.context.perceived(background))
        let record = imaging_edge_matte(matte: matte, reach: Float(radius))
        return EffectDraw(record, reach: .square(record.held.reach * Float(frame.context.pixelLength)))
    }
}
