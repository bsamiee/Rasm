internal import Containers
public import CoreGraphics
public import EffectsLayout
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GenieTransition: PairedTransition {
    public var target: CGRect
    public var edge: SwiftUI.Edge = .bottom
    public var near: ClosedRange<Float> = 0...1
    public var far: ClosedRange<Float> = 0...1
    public var fade: ClosedRange<Float> = 0.85...1
    public var kept: Float = 0

    public func picture(in stage: TransitionStage) -> PictureTransition<effect_transition_genie> {
        .dock.with { picture in
            picture.geometry.into = stage.share(of: target)
            (picture.geometry.near, picture.geometry.far, picture.geometry.kept) = (near.ends, far.ends, kept)
            picture.scene.camera.dissolve.leaving = fade.ends
            picture.geometry.edge =
                switch edge.physical(in: stage.frame.context.isRTL ? .rightToLeft : .leftToRight) {
                case .bottom: .bottom
                case .leading: .left
                case .top: .top
                case .trailing: .right
                }
            picture.followsLayoutDirection = false
        }
    }
}
