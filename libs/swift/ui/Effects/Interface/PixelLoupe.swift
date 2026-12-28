public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PixelLoupe: DrawnEffect {
    public var center: CGPoint
    public var zoom: CGFloat
    public var region: SurfaceRegion? = nil
    public var marked: SIMD2<Int32> = .zero
    public var grid: Color = .black.opacity(0.5)
    public var mark: Color = .white
    public var gridZoom: ClosedRange<Float> = 5...7

    public var authoredColors: Set<Color> { [grid, mark] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let region = region ?? .whole(frame.bounds.size, in: context)
        let zoom = zoom.isFinite ? max(1, zoom) : 1
        let anchor = CGPoint(x: region.frame.midX, y: region.frame.midY)
        let read = CGPoint(x: center.x.isFinite ? center.x : anchor.x, y: center.y.isFinite ? center.y : anchor.y)
        let inset = (1 - 1 / zoom) / 2
        var record = effect_loupe()
        (record.region, record.zoom) = (region.record(isRTL: context.isRTL), Float(zoom))
        (record.grid, record.mark) = (context.resolveLinearSRGB(grid), context.resolveLinearSRGB(mark))
        (record.center, record.anchor) = (SIMD2(Float(read.x), Float(read.y)), SIMD2(Float(anchor.x), Float(anchor.y)))
        (record.marked, record.onset) = (SIMD2<Float>(marked), SIMD2(gridZoom.lowerBound, gridZoom.upperBound))
        let reach = CGSize(
            width: abs(read.x - anchor.x) + region.frame.width * inset + context.pixelLength, height: abs(read.y - anchor.y) + region.frame.height * inset + context.pixelLength)
        return EffectDraw(InterfaceMark.loupe, record, reach: reach)
    }
}
