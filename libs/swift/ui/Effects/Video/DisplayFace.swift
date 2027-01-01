internal import Containers
internal import EffectsLayout
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct DisplayFace: DrawnEffect {
    public var display: imaging_display = .televisionLcd
    public var view: imaging_display_viewing? = nil

    public var drivers: EffectDriver { display.screen.rate > 0 && (display.cells.dither > 0 || seen.shutter > 0) ? .clock : [] }
    public var withoutFlashes: Self { with { face in face.view = seen.unshuttered } }

    private var seen: imaging_display_viewing { display.viewed(from: view) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let shown = display.screen.rate > 0 ? imaging_display_viewing_shown(seen, Float(frame.context.paced(Double(display.screen.rate))), frame.context.looped(frame.context.time)) : seen
        let fitted = imaging_display_fitted(display, Float(size.width), Float(size.height))
        return EffectDraw(effect_display(view: shown), payload: RecordRows([fitted]), reach: size, spread: .zero).with { draw in
            draw.usesPyramid = imaging_display_halo_radius(fitted.screen.face.glass) > 0
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_display {
    func viewed(from view: imaging_display_viewing?) -> imaging_display_viewing {
        switch view {
        case let view? where abs(view.distance) > 0: view
        default: imaging_display_view(self)
        }
    }
}

extension imaging_display_viewing {
    var unshuttered: Self {
        var view = self
        view.shutter = 0
        return view
    }
}
