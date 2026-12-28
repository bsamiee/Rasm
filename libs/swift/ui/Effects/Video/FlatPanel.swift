internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum VideoFunction: String, EffectFunction {
    case panel = "effect_flat_panel"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
}

@MemberwiseInit(.public) public struct FlatPanel: DrawnEffect {
    public var panel: Display_panel = .televisionLcd
    public var view: Display_view? = nil

    private var seen: Display_view { view ?? display_panel_view(panel) }

    public var drivers: EffectDriver { panel.screen.rate > 0 && (panel.dither > 0 || seen.shutter > 0) ? .clock : [] }
    public var withoutFlashes: Self { with { effect in effect.view = seen.steady } }

    public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.panel, rhs.panel) && identical(lhs.seen, rhs.seen) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let shown = panel.screen.rate > 0 ? display_view_shown(seen, panel.screen.rate, frame.context.time) : seen
        var fitted = panel
        fitted.screen.face.size.x = panel.screen.face.size.y * Float(size.width / max(size.height, .leastNormalMagnitude))
        return EffectDraw(VideoFunction.panel, effect_flat_panel(view: shown), payload: Data(elements: [fitted]), reach: size, spread: .zero)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == FlatPanel { public static var flatPanel: Self { Self() } }

extension Display_view {
    fileprivate var steady: Self {
        var view = self
        view.shutter = 0
        return view
    }
}
