internal import EffectsLayout
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DisplayFace: DrawnEffect {
    public var display: imaging_display = .televisionLcd
    public var view: Display_view? = nil

    private var seen: Display_view { view ?? imaging_display_view(display) }

    public var drivers: EffectDriver { display.screen.rate > 0 && (display.cells.dither > 0 || seen.shutter > 0) ? .clock : [] }
    public var withoutFlashes: Self { with { effect in effect.view = seen.steady } }

    public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.display, rhs.display) && identical(lhs.seen, rhs.seen) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let shown = display.screen.rate > 0 ? display_view_shown(seen, Float(frame.context.paced(Double(display.screen.rate))), frame.context.looped(frame.context.time)) : seen
        let fitted = imaging_display_fitted(display, Float(size.width), Float(size.height))
        return EffectDraw(effect_display(view: shown), payload: Data(elements: [fitted]), reach: size, spread: .zero)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == DisplayFace { public static var displayFace: Self { Self() } }

extension Display_view {
    internal var steady: Self {
        var view = self
        view.shutter = 0
        return view
    }
}
