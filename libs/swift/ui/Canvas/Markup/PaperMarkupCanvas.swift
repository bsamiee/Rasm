public import CoreGraphics
public import Foundation
internal import Interface
internal import MemberwiseInit
public import PaperKit
public import PencilKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaperMarkupAdornmentEvent: Sendable {
    case tapped(UUID)
    case moved(UUID, MarkupAdornment.Anchor)
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct PaperMarkupCanvas: View {
    @Init(.public, label: "_") let markup: Binding<PaperMarkup>
    @Init(.public) let features: FeatureSet?
    @Init(.public) let maximumLinearExposure: CGFloat?
    @Init(.public) let configureInitialScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?
    @Init(.public) private let zoomRange: ClosedRange<CGFloat>?
    @Init(.public) let selection: Binding<Set<MarkupOrderedSet.ElementID>>?
    @Init(.public) let visibleFrame: Binding<CGRect>?
    @Init(.public) let adornments: Binding<[MarkupAdornment]>?
    @Init(.public) let adornmentAnchor: (@MainActor (UUID, MarkupAdornment.Anchor) -> MarkupAdornment.Anchor?)?
    @Init(.public) let onAdornment: (@MainActor (PaperMarkupAdornmentEvent, PaperMarkup) -> PaperMarkup?)?
    @Init(.public) let onBeginDrawing: (@MainActor () -> Void)?

    var validZoomRange: ClosedRange<CGFloat>? { zoomRange.flatMap { $0.lowerBound > 0 && $0.upperBound.isFinite ? $0 : nil } }

    public var body: some View { PaperMarkupSurface(configuration: self).accessibilityLabel(Text("Markup", bundle: .module)).observeWindow() }
}

private struct PaperMarkupSurface: NSViewControllerRepresentable {
    let configuration: PaperMarkupCanvas

    func makeNSViewController(context _: Context) -> PaperMarkupEditor { PaperMarkupEditor() }

    func updateNSViewController(_ controller: PaperMarkupEditor, context: Context) { controller.update(configuration, environment: context.environment, transaction: context.transaction) }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor, coordinator _: Void) { controller.detach() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PaperMarkup {
    public init(drawing: PKDrawing, bounds: CGRect) {
        self.init(bounds: bounds)
        subelements.append(contentsOf: drawing.strokes.lazy.map { stroke in stroke as any Markup })
    }
}

extension PKDrawing {
    public init?(paperMarkup: PaperMarkup) {
        let elements = paperMarkup.subelements
        let strokes = elements.ids.compactMap { element -> PKStroke? in
            switch element {
            case .stroke(let id):
                elements[id].map { stroke in
                    PKStroke(
                        ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed, id: id, renderGroupID: stroke.renderGroupID,
                        renderState: stroke.renderState)
                }
            default: nil
            }
        }
        switch paperMarkup.backgroundColor {
        case nil where strokes.count == elements.count: self.init(strokes: strokes)
        default: return nil
        }
    }
}
