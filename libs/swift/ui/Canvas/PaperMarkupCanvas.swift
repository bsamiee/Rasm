internal import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Interface
internal import MemberwiseInit
public import PaperKit
public import PencilKit
@unsafe @preconcurrency internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaperMarkupAdornmentEvent: Sendable {
    case tapped(UUID)
    case moved(UUID, MarkupAdornment.Anchor)
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct PaperMarkupCanvas: View {
    @Init(.public, label: "_") fileprivate let markup: Binding<PaperMarkup>
    @Init(.public) fileprivate let features: FeatureSet?
    @Init(.public) fileprivate let maximumLinearExposure: CGFloat?
    @Init(.public) fileprivate let configureInitialScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?
    @Init(.public) private let zoomRange: ClosedRange<CGFloat>?
    @Init(.public) fileprivate let selection: Binding<Set<MarkupOrderedSet.ElementID>>?
    @Init(.public) fileprivate let visibleFrame: Binding<CGRect>?
    @Init(.public) fileprivate let adornments: Binding<[MarkupAdornment]>?
    @Init(.public) fileprivate let adornmentAnchor: (@MainActor (UUID, MarkupAdornment.Anchor) -> MarkupAdornment.Anchor?)?
    @Init(.public) fileprivate let onAdornment: (@MainActor (PaperMarkupAdornmentEvent, PaperMarkup) -> PaperMarkup?)?
    @Init(.public) fileprivate let onBeginDrawing: (@MainActor () -> Void)?

    fileprivate var validZoomRange: ClosedRange<CGFloat>? { zoomRange.flatMap { $0.lowerBound > 0 && $0.upperBound.isFinite ? $0 : nil } }

    public var body: some View { PaperMarkupSurface(configuration: self).accessibilityLabel(Text("Markup", bundle: .module)) }
}

private struct PaperMarkupSurface: NSViewControllerRepresentable {
    let configuration: PaperMarkupCanvas

    func makeNSViewController(context _: Context) -> PaperMarkupEditor { PaperMarkupEditor() }

    func updateNSViewController(_ controller: PaperMarkupEditor, context: Context) { controller.update(configuration, environment: context.environment, transaction: context.transaction) }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor, coordinator _: Void) { controller.detach() }
}

@MainActor private final class PaperMarkupEditor: NSViewController, @MainActor PaperMarkupViewController.Delegate {
    private struct Session {
        let paper: PaperMarkupViewController
        let defaultZoomRange: ClosedRange<CGFloat>
        var accepted: PaperMarkup
        var requestedFrame: CGRect?
        var restoreFrame: CGRect?
    }

    private let layout = NSStackView()
    private let localUndo = UndoManager()
    private var toolbar: MarkupToolbarViewController?
    private var session: Session?
    private var configuration: PaperMarkupCanvas?
    private weak var documentUndo: UndoManager?
    private var windowObservation: WindowObservation?
    private var editingEnabled = false
    private var synchronizing = false
    private var committing = false
    private var pendingSync: Task<Void, Never>?

    override var undoManager: UndoManager? { editingEnabled ? documentUndo ?? localUndo : super.undoManager }

    // --- [LIFECYCLE]

    override func loadView() {
        layout.orientation = .vertical
        layout.distribution = .fill
        layout.wantsLayer = true
        view = layout
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        windowObservation = (unsafe view.window).map { window in
            WindowObservation(for: window) { [weak self] event, _ in
                switch event {
                case .changedScreen, .screenParametersChanged, .changedBackingProperties: self?.applyDisplayDynamicRange()
                default: break
                }
            }
        }
        synchronize()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        windowObservation = nil
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        switch (session?.paper, session?.restoreFrame) {
        case (let paper?, let frame?) where !paper.view.bounds.isEmpty:
            session?.restoreFrame = nil
            paper.contentVisibleFrame = frame
        default: break
        }
    }

    func update(_ configuration: PaperMarkupCanvas, environment: EnvironmentValues, transaction: Transaction) {
        loadViewIfNeeded()
        self.configuration = configuration
        documentUndo = environment.undoManager
        editingEnabled = environment.isEnabled
        synchronize(animated: transaction.animation != nil && !transaction.disablesAnimations)
    }

    func detach() {
        pendingSync.take()?.cancel()
        windowObservation = nil
        configuration = nil
        documentUndo = nil
        removePaper()
        removeToolbar()
        localUndo.removeAllActions()
    }

    // --- [HOSTING]

    private func authoredFeatureSet(for options: PaperMarkupCanvas) -> FeatureSet {
        var features = options.features ?? .latest
        let limit = [options.features?.colorMaximumLinearExposure, options.maximumLinearExposure].compactMap(\.self).filter(\.isFinite).min()
        features.colorMaximumLinearExposure = limit.map { max(1, $0) } ?? features.colorMaximumLinearExposure
        return features
    }

    private func applyDisplayDynamicRange() {
        switch configuration {
        case nil: ()
        case let options?:
            let authoredLimit = authoredFeatureSet(for: options).colorMaximumLinearExposure
            let screenHeadroom = unsafe view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
            let clampedScreen = screenHeadroom.isFinite ? max(1, screenHeadroom) : 1
            let clampedAuthored = authoredLimit.isFinite ? max(1, authoredLimit) : 1
            let effectiveHeadroom = min(clampedAuthored, clampedScreen)
            let dynamicRange: CALayer.DynamicRange = effectiveHeadroom > 1 ? .high : .standard
            let layers = [layout.layer, session?.paper.view.layer, toolbar?.view.layer].compactMap(\.self)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layers.forEach { layer in
                layer.preferredDynamicRange = dynamicRange
                layer.contentsHeadroom = effectiveHeadroom
            }
            CATransaction.commit()
        }
    }

    private func synchronize(animated: Bool = false) {
        switch (committing || synchronizing, configuration, configuration?.markup.wrappedValue) {
        case (false, let options?, let markup?):
            synchronizing = true
            defer { synchronizing = false }
            let features = authoredFeatureSet(for: options)

            let nativeToolbar = configureToolbar(for: features)
            let paper: PaperMarkupViewController
            switch session {
            case let current? where current.accepted.id == markup.id && current.paper.supportedFeatureSet == features: paper = current.paper
            default: paper = replacePaper(with: markup, using: nativeToolbar, options: options)
            }
            func assign<Value: Equatable>(_ value: Value, to field: ReferenceWritableKeyPath<PaperMarkupViewController, Value>) {
                (paper[keyPath: field] != value ? paper : nil)?[keyPath: field] = value
            }
            let selected = options.selection?.wrappedValue ?? paper.selection
            assign(markup, to: \.markup)
            session?.accepted = markup
            assign(selected.filter { markup.subelements[$0] != nil }, to: \.selection)
            assign(options.validZoomRange ?? session?.defaultZoomRange ?? paper.zoomRange, to: \.zoomRange)
            switch options.visibleFrame?.wrappedValue {
            case let frame? where frame != session?.requestedFrame && frame.isFiniteNonEmpty:
                session?.requestedFrame = frame
                session?.restoreFrame = paper.view.bounds.isEmpty ? frame : nil
                switch session?.restoreFrame {
                case nil where frame != paper.contentVisibleFrame: paper.setContentVisibleFrame(frame, animated: animated)
                default: break
                }
            default: break
            }
            assign(options.adornments?.wrappedValue ?? [], to: \.adornments)
            nativeToolbar.delegate = editingEnabled ? paper : nil
            nativeToolbar.view.isHidden = !editingEnabled
            paper.isEditable = editingEnabled
            paper.delegate = self
            applyDisplayDynamicRange()
        case (false, _, nil):
            removePaper()
            toolbar?.delegate = nil
            toolbar?.view.isHidden = true
        default: break
        }
    }

    private func configureToolbar(for features: FeatureSet) -> MarkupToolbarViewController {
        switch toolbar {
        case let current? where current.supportedFeatureSet == features: return current
        default:
            removeToolbar()
            let replacement = MarkupToolbarViewController(supportedFeatureSet: features)
            addChild(replacement)
            replacement.view.setContentHuggingPriority(.defaultHigh, for: .vertical)
            layout.insertArrangedSubview(replacement.view, at: 0)
            switch session?.paper {
            case let paper? where features.contains(.drawing):
                switch paper.drawingTool as? PKInkingTool {
                case let ink? where !features.inks.contains(ink.inkType): break
                default: replacement.selectedDrawingTool = paper.drawingTool
                }
                switch replacement.indirectPointerTouchModes.first(where: { $0 == paper.indirectPointerTouchMode }) {
                case let mode?: replacement.selectedIndirectPointerTouchMode = mode
                case nil: break
                }
            default: break
            }
            toolbar = replacement
            return replacement
        }
    }

    private func removeToolbar() {
        let previous = toolbar.take()
        previous?.delegate = nil
        previous?.view.removeFromSuperview()
        previous?.removeFromParent()
    }

    private func removePaper() {
        let paper = session.take()?.paper
        paper?.delegate = nil
        paper?.view.removeFromSuperview()
        paper?.removeFromParent()
    }

    private func replacePaper(with markup: PaperMarkup, using toolbar: MarkupToolbarViewController, options: PaperMarkupCanvas) -> PaperMarkupViewController {
        let previous: Session?
        switch session {
        case let current? where current.accepted.id == markup.id: previous = current
        default:
            localUndo.removeAllActions()
            previous = nil
        }
        let selection = previous?.paper.selection ?? []
        let savedFrame = previous?.restoreFrame ?? previous?.paper.contentVisibleFrame
        let savedScale = previous?.paper.scrollConfiguration.zoomScale
        removePaper()
        let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: toolbar.supportedFeatureSet)
        paper.isEditable = editingEnabled
        paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
        paper.drawingTool = toolbar.selectedDrawingTool
        paper.view.wantsLayer = true
        addChild(paper)
        layout.addArrangedSubview(paper.view)
        paper.view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        let defaultZoomRange = paper.zoomRange
        paper.zoomRange = options.validZoomRange ?? defaultZoomRange
        options.configureInitialScroll?(paper.scrollConfiguration)
        switch savedScale {
        case let scale?: paper.scrollConfiguration.zoomScale = scale
        case nil: break
        }
        paper.selection = selection.filter { markup.subelements[$0] != nil }
        session = Session(paper: paper, defaultZoomRange: defaultZoomRange, accepted: markup, restoreFrame: savedFrame.flatMap { $0.isFiniteNonEmpty ? $0 : nil })
        return paper
    }

    // --- [EDITS]

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) {
        switch paper.markup {
        case let edited?: apply(edited, from: paper)
        case nil: break
        }
    }

    func paperMarkupViewControllerDidBeginDrawing(_ paper: PaperMarkupViewController) {
        switch session?.paper === paper {
        case true: configuration?.onBeginDrawing?()
        case false: ()
        }
    }

    func paperMarkupViewControllerDidChangeSelection(_ paper: PaperMarkupViewController) {
        switch (!synchronizing && session?.paper === paper, configuration?.selection) {
        case (true, let selection?) where selection.wrappedValue != paper.selection: selection.wrappedValue = paper.selection
        default: break
        }
    }

    func paperMarkupViewControllerDidChangeContentVisibleFrame(_ paper: PaperMarkupViewController) {
        switch (!synchronizing && session?.paper === paper, configuration?.visibleFrame, paper.contentVisibleFrame) {
        case (true, let binding?, let frame) where frame.isFiniteNonEmpty:
            session?.requestedFrame = frame
            switch binding.wrappedValue == frame {
            case false: binding.wrappedValue = frame
            case true: ()
            }
        default: break
        }
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didTapAdornmentWithID id: UUID) { runAdornmentAction(.tapped(id), in: paper) }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, willUpdateAdornmentWithID id: UUID, toProposedAnchor proposed: MarkupAdornment.Anchor) -> MarkupAdornment.Anchor? {
        switch (editingEnabled && session?.paper === paper, configuration?.adornmentAnchor) {
        case (true, let admit?): admit(id, proposed)
        case (true, nil): proposed
        default: nil
        }
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didUpdateAdornmentWithID id: UUID, toAnchor anchor: MarkupAdornment.Anchor) {
        switch (editingEnabled && session?.paper === paper, configuration?.adornments) {
        case (true, let binding?):
            binding.wrappedValue = binding.wrappedValue.map { adornment in
                var moved = adornment
                moved.anchor = adornment.id == id ? anchor : adornment.anchor
                return moved
            }
        default: break
        }
        runAdornmentAction(.moved(id, anchor), in: paper)
    }

    private func runAdornmentAction(_ event: PaperMarkupAdornmentEvent, in paper: PaperMarkupViewController) {
        switch (editingEnabled && !committing && !synchronizing, session, configuration?.onAdornment) {
        case (true, let current?, let action?) where current.paper === paper:
            switch action(event, current.accepted) {
            case let updated?: apply(updated, from: paper)
            case nil: break
            }
        default: break
        }
    }

    private func apply(_ proposed: PaperMarkup, from paper: PaperMarkupViewController) {
        switch (committing || synchronizing, session, configuration?.markup) {
        case (false, let session?, let field?) where session.paper === paper && proposed != session.accepted:
            committing = true
            defer { committing = false }
            let applies = editingEnabled && paper.isEditable && proposed.id == session.accepted.id && field.wrappedValue == session.accepted
            switch applies {
            case true: field.wrappedValue = proposed
            case false: ()
            }
            let held = field.wrappedValue
            switch (applies && paper.markup == held, self.session?.paper === paper) {
            case (true, true): self.session?.accepted = held
            case (_, true):
                paper.delegate = nil
                toolbar?.delegate = nil
                pendingSync?.cancel()
                pendingSync = Task { @MainActor [weak self, weak paper] in
                    switch (Task.isCancelled, self) {
                    case (false, let owner?) where owner.session?.paper === paper:
                        owner.pendingSync = nil
                        owner.synchronize()
                    default: break
                    }
                }
            default: break
            }
        default: break
        }
    }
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
        let strokes = zip(elements.ids, elements.strokes).compactMap { element, stroke -> PKStroke? in
            switch element {
            case .stroke(let id):
                return PKStroke(
                    ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed, id: id, renderGroupID: stroke.renderGroupID,
                    renderState: stroke.renderState)
            default: return nil
            }
        }
        switch paperMarkup.backgroundColor {
        case nil where strokes.count == elements.count: self.init(strokes: strokes)
        default: return nil
        }
    }
}
