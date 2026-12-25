internal import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Interface
public import PaperKit
public import PencilKit
@unsafe @preconcurrency internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaperMarkupAdornmentEvent: Sendable {
    case tapped(UUID)
    case moved(UUID, MarkupAdornment.Anchor)
}

@MainActor public struct EditableField<ID: Hashable, Value> {
    public let id: ID
    private let read: @MainActor (ID) -> Value?
    private let write: @MainActor (ID, Value, Value, Transaction) -> Value?

    public init(id: ID, read: @escaping @MainActor (_ id: ID) -> Value?, commit: @escaping @MainActor (_ id: ID, _ expected: Value, _ proposed: Value, _ transaction: Transaction) -> Value?) {
        self.id = id
        self.read = read
        self.write = commit
    }

    public var value: Value? { read(id) }

    @discardableResult public func commit(_ proposed: Value, replacing expected: Value, transaction: Transaction = .init()) -> Value? { write(id, expected, proposed, transaction) }

    public func binding(fallback: @autoclosure @escaping @MainActor () -> Value) -> Binding<Value> {
        Binding(get: { read(id) ?? fallback() }, set: { proposed, transaction in _ = write(id, read(id) ?? fallback(), proposed, transaction) })
    }
}

public struct PaperMarkupCanvas<ID: Hashable>: View {
    let markup: EditableField<ID, PaperMarkup>
    let features: FeatureSet?
    let maximumLinearExposure: CGFloat?
    let configureInitialScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)?
    let validZoomRange: ClosedRange<CGFloat>?
    let selection: Binding<Set<MarkupOrderedSet.ElementID>>?
    let visibleFrame: Binding<CGRect>?
    let adornments: Binding<[MarkupAdornment]>?
    let adornmentAnchor: (@MainActor (UUID, MarkupAdornment.Anchor) -> MarkupAdornment.Anchor?)?
    let onAdornment: (@MainActor (PaperMarkupAdornmentEvent, PaperMarkup) -> PaperMarkup?)?

    public init(
        markup: EditableField<ID, PaperMarkup>, features: FeatureSet? = nil, maximumLinearExposure: CGFloat? = nil,
        configureInitialScroll: (@MainActor (PaperMarkupViewController.ScrollConfiguration) -> Void)? = nil, zoomRange: ClosedRange<CGFloat>? = nil,
        selection: Binding<Set<MarkupOrderedSet.ElementID>>? = nil, visibleFrame: Binding<CGRect>? = nil, adornments: Binding<[MarkupAdornment]>? = nil,
        adornmentAnchor: (@MainActor (UUID, MarkupAdornment.Anchor) -> MarkupAdornment.Anchor?)? = nil, onAdornment: (@MainActor (PaperMarkupAdornmentEvent, PaperMarkup) -> PaperMarkup?)? = nil
    ) {
        self.markup = markup
        self.features = features
        self.maximumLinearExposure = maximumLinearExposure
        self.configureInitialScroll = configureInitialScroll
        validZoomRange = zoomRange.flatMap { range in range.lowerBound > 0 && range.upperBound.isFinite ? range : nil }
        self.selection = selection
        self.visibleFrame = visibleFrame
        self.adornments = adornments
        self.adornmentAnchor = adornmentAnchor
        self.onAdornment = onAdornment
    }

    public var body: some View { markup.value.map { _ in PaperMarkupSurface(configuration: self).id(markup.id).accessibilityLabel(Text("Markup", bundle: .module)) } }
}

private struct PaperMarkupSurface<ID: Hashable>: NSViewControllerRepresentable {
    let configuration: PaperMarkupCanvas<ID>

    func makeNSViewController(context _: Context) -> PaperMarkupEditor<ID> { PaperMarkupEditor<ID>() }

    func updateNSViewController(_ controller: PaperMarkupEditor<ID>, context: Context) { controller.update(configuration, environment: context.environment) }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor<ID>, coordinator _: Void) { controller.detach() }
}

@MainActor private final class PaperMarkupEditor<ID: Hashable>: NSViewController, @MainActor PaperMarkupViewController.Delegate {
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
    private var configuration: PaperMarkupCanvas<ID>?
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

    func update(_ configuration: PaperMarkupCanvas<ID>, environment: EnvironmentValues) {
        loadViewIfNeeded()
        self.configuration = configuration
        documentUndo = environment.undoManager
        editingEnabled = environment.isEnabled
        synchronize()
    }

    func detach() {
        pendingSync?.cancel()
        pendingSync = nil
        windowObservation = nil
        configuration = nil
        documentUndo = nil
        removePaper()
        toolbar?.delegate = nil
        toolbar?.view.removeFromSuperview()
        toolbar?.removeFromParent()
        toolbar = nil
        localUndo.removeAllActions()
    }

    // --- [HOSTING]

    private func authoredFeatureSet(for options: PaperMarkupCanvas<ID>) -> FeatureSet {
        let base = options.features ?? .latest
        let authoredLimits = [options.features?.colorMaximumLinearExposure, options.maximumLinearExposure].compactMap { value in value.flatMap { $0.isFinite ? max(1, $0) : nil } }
        var features = base
        features.colorMaximumLinearExposure = authoredLimits.min() ?? base.colorMaximumLinearExposure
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

    private func synchronize() {
        switch (committing || synchronizing, configuration, configuration?.markup.value) {
        case (false, let options?, let markup?):
            synchronizing = true
            defer { synchronizing = false }
            let features = authoredFeatureSet(for: options)

            let nativeToolbar = configureToolbar(for: features)
            let paper: PaperMarkupViewController
            switch session {
            case let current? where current.accepted.id == markup.id && current.paper.supportedFeatureSet == features: paper = current.paper
            default:
                switch session?.accepted.id == markup.id ? nil : markup.id {
                case .some: localUndo.removeAllActions()
                case nil: break
                }
                paper = replacePaper(with: markup, using: nativeToolbar, options: options)
            }
            let selected = options.selection?.wrappedValue ?? paper.selection
            switch paper.markup == markup {
            case false: paper.markup = markup
            case true: ()
            }
            session?.accepted = markup
            let selection = selected.filter { markup.subelements[$0] != nil }
            switch paper.selection == selection {
            case false: paper.selection = selection
            case true: ()
            }
            switch options.validZoomRange ?? session?.defaultZoomRange {
            case let range? where range != paper.zoomRange: paper.zoomRange = range
            default: break
            }
            switch options.visibleFrame?.wrappedValue {
            case let frame? where frame != session?.requestedFrame && frame.isFiniteNonEmpty:
                session?.requestedFrame = frame
                session?.restoreFrame = paper.view.bounds.isEmpty ? frame : nil
                switch session?.restoreFrame {
                case nil where frame != paper.contentVisibleFrame: paper.contentVisibleFrame = frame
                default: break
                }
            default: break
            }
            let adornments = options.adornments?.wrappedValue ?? []
            switch paper.adornments == adornments {
            case false: paper.adornments = adornments
            case true: ()
            }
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
            let previous = toolbar
            previous?.delegate = nil
            previous?.view.removeFromSuperview()
            previous?.removeFromParent()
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

    private func removePaper() {
        switch session.take() {
        case let current?:
            current.paper.delegate = nil
            current.paper.view.removeFromSuperview()
            current.paper.removeFromParent()
        case nil: break
        }
    }

    private func replacePaper(with markup: PaperMarkup, using toolbar: MarkupToolbarViewController, options: PaperMarkupCanvas<ID>) -> PaperMarkupViewController {
        let previous = session?.accepted.id == markup.id ? session : nil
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
                switch adornment.id {
                case id: MarkupAdornment(id: id, anchor: anchor, imageConfiguration: adornment.imageConfiguration, dragRegion: adornment.dragRegion, scalesWithZoom: adornment.scalesWithZoom)
                default: adornment
                }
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
            let applies = editingEnabled && paper.isEditable && proposed.id == session.accepted.id && field.value == session.accepted
            let updated = applies ? field.commit(proposed, replacing: session.accepted) : nil
            switch (updated, self.session?.paper === paper) {
            case (let accepted?, true) where self.configuration?.markup.value == accepted && paper.markup == accepted: self.session?.accepted = accepted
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
        subelements.append(contentsOf: drawing.strokes)
    }
}

extension PKDrawing {
    public init?(paperMarkup: PaperMarkup) {
        let elements = paperMarkup.subelements
        let decoded: [PKStroke] = elements.ids.compactMap { element in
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
        case nil where decoded.count == elements.count: self.init(strokes: decoded)
        default: return nil
        }
    }
}
