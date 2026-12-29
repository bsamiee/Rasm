internal import Containers
public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ContainerTransition: PairedTransition {
    public var from: CGRect
    public var to: CGRect
    public var fromRadius: EffectLength = 12
    public var toRadius: EffectLength = 20
    public var crossing: ClosedRange<Float> = 0.175...0.825
    public var outlines: TransitionFieldGrid? = nil
    public var shadow: EffectColor = .clear
    public var shadowFeather: EffectLength = 8

    public var authoredColors: [EffectColor] { [shadow] }

    public func picture(in stage: TransitionStage) -> PictureTransition<effect_transition_container> {
        let length = { (length: EffectLength) in Float(stage.frame.points(length)) }
        let container = effect_transition_container(
            from_rect: stage.share(of: from), to_rect: stage.share(of: to), shadow: .zero, from_radius: length(fromRadius), to_radius: length(toRadius), shadow_feather: length(shadowFeather),
            drawn: outlines == nil ? 0 : 1)
        return PictureTransition(container).painting(\.container.shadow, shadow).with { picture in
            picture.guide = outlines.map { grid in .sampled(grid, influence: 0) }
            picture.scene.frame.fit = .covering
            (picture.scene.camera.dissolve.leaving, picture.scene.camera.dissolve.arriving) = (crossing.ends, crossing.ends)
            (picture.measuresPoints, picture.followsLayoutDirection) = (true, false)
        }
    }
}
