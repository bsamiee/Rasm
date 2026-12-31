internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import PaperKit
internal import PencilKit
@unsafe @preconcurrency internal import QuartzCore
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class PaperMarkupEditor: NSViewController, @MainActor PaperMarkupViewController.Delegate {
    private struct Session {
        let paper: PaperMarkupViewController
        let defaultZoomRange: ClosedRange<CGFloat>
        var accepted: PaperMarkup
        var boundFrame: CGRect?
        var request: (frame: CGRect, glides: Bool)?
    }

    private let layout = NSStackView()
    private var localUndo = UndoManager()
    private var inputs: (options: PaperMarkupCanvas, headroom: CGFloat, glides: Bool)?
    private var toolbar: MarkupToolbarViewController?
    private var session: Session?
    private var reconciliation: Task<Void, any Error>?
    private weak var documentUndo: UndoManager?
    private var isEditable = false
    private var isWriting = false

    override var undoManager: UndoManager? { isEditable ? documentUndo ?? localUndo : super.undoManager }

    // --- [LIFECYCLE]

    override func loadView() {
        layout.orientation = .vertical
        layout.distribution = .fill
        layout.wantsLayer = true
        view = layout
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        reveal()
    }

    func update(_ options: PaperMarkupCanvas, environment: EnvironmentValues, transaction: Transaction) {
        loadViewIfNeeded()
        let glides = transaction.animation != nil && !transaction.disablesAnimations && environment.motionPolicy.permitsMotion
        (inputs, documentUndo, isEditable) = ((options, environment.windowObserver?.screenHeadroom ?? 1, glides), environment.undoManager, environment.isEnabled)
        synchronize()
    }

    func detach() {
        reconciliation.take()?.cancel()
        inputs = nil
        retirePaper()
        retireToolbar()
        localUndo.removeAllActions()
    }

    // --- [HOSTING]

    private func synchronize() {
        switch inputs {
        case let inputs? where !isWriting:
            reconciliation.take()?.cancel()
            isWriting = true
            present(inputs.options, headroom: inputs.headroom, glides: inputs.glides)
            isWriting = false
        case .some: reconcile()
        case nil: ()
        }
    }

    private func reconcile(when isStale: Bool = true) { reconciliation = isStale ? synchronizing() : reconciliation }

    private func synchronizing() -> Task<Void, any Error> {
        Task { [weak self] in
            try Task.checkCancellation()
            self?.synchronize()
        }
    }

    private func present(_ options: PaperMarkupCanvas, headroom: CGFloat, glides: Bool) {
        let markup = options.markup.wrappedValue
        var features = options.features ?? .latest
        let limits = [options.features?.colorMaximumLinearExposure, options.maximumLinearExposure].compactMap(\.self).filter(\.isFinite)
        features.colorMaximumLinearExposure = limits.min().map { max(1, $0) } ?? features.colorMaximumLinearExposure
        let toolbar = fittedToolbar(for: features)
        let paper = fittedPaper(for: markup, using: toolbar, options: options)
        func assign<Value: Equatable>(_ value: Value, to field: ReferenceWritableKeyPath<PaperMarkupViewController, Value>) {
            switch value {
            case paper[keyPath: field]: ()
            default: paper[keyPath: field] = value
            }
        }
        assign(markup, to: \.markup)
        assign((options.selection?.wrappedValue ?? paper.selection).filter { markup.subelements[$0] != nil }, to: \.selection)
        assign(options.validZoomRange ?? session?.defaultZoomRange ?? paper.zoomRange, to: \.zoomRange)
        assign(options.adornments?.wrappedValue ?? [], to: \.adornments)
        session?.accepted = markup
        switch options.visibleFrame?.wrappedValue {
        case let frame? where frame != session?.boundFrame && frame.isFiniteNonEmpty:
            session?.boundFrame = frame
            session?.request = (frame, glides)
            reveal()
        case .some, nil: ()
        }
        paper.delegate = self
        paper.isEditable = isEditable
        toolbar.delegate = isEditable ? paper : nil
        toolbar.view.isHidden = !isEditable
        let range: CALayer.DynamicRange = min(features.colorMaximumLinearExposure, headroom) > 1 ? .high : .standard
        [layout.layer, paper.view.layer, toolbar.view.layer].forEach { layer in layer?.preferredDynamicRange = range }
    }

    private func reveal() {
        switch session {
        case let current? where !current.paper.view.bounds.isEmpty:
            session?.request = nil
            switch current.request {
            case (let frame, true)?: current.paper.setContentVisibleFrame(frame, animated: true)
            case (let frame, false)?: current.paper.contentVisibleFrame = frame
            case nil: ()
            }
        case .some, nil: ()
        }
    }

    private func fittedToolbar(for features: FeatureSet) -> MarkupToolbarViewController {
        switch toolbar {
        case let current? where current.supportedFeatureSet == features: return current
        case .some, nil:
            retireToolbar()
            let replacement = MarkupToolbarViewController(supportedFeatureSet: features)
            let (tool, mode) = (session?.paper.drawingTool, session?.paper.indirectPointerTouchMode)
            let isSupported = features.contains(.drawing) && (tool as? PKInkingTool).map { features.inks.contains($0.inkType) } != false
            replacement.selectedDrawingTool = (isSupported ? tool : nil) ?? replacement.selectedDrawingTool
            replacement.selectedIndirectPointerTouchMode = replacement.indirectPointerTouchModes.first { $0 == mode } ?? replacement.selectedIndirectPointerTouchMode
            addChild(replacement)
            replacement.view.setContentHuggingPriority(.defaultHigh, for: .vertical)
            layout.insertArrangedSubview(replacement.view, at: 0)
            toolbar = replacement
            return replacement
        }
    }

    private func fittedPaper(for markup: PaperMarkup, using toolbar: MarkupToolbarViewController, options: PaperMarkupCanvas) -> PaperMarkupViewController {
        let held = session.flatMap { session in session.accepted.id == markup.id ? session : nil }
        switch held?.paper {
        case let paper? where paper.supportedFeatureSet == toolbar.supportedFeatureSet: return paper
        case let previous:
            localUndo = previous == nil ? UndoManager() : localUndo
            let (selection, scale) = (previous?.selection ?? [], previous?.scrollConfiguration.zoomScale)
            let frame = held?.request?.frame ?? previous?.contentVisibleFrame
            retirePaper()
            let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: toolbar.supportedFeatureSet)
            paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
            paper.drawingTool = toolbar.selectedDrawingTool
            paper.view.wantsLayer = true
            addChild(paper)
            layout.addArrangedSubview(paper.view)
            paper.view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
            session = Session(paper: paper, defaultZoomRange: paper.zoomRange, accepted: markup, request: frame.flatMap { $0.isFiniteNonEmpty ? ($0, false) : nil })
            paper.zoomRange = options.validZoomRange ?? paper.zoomRange
            options.configureInitialScroll?(paper.scrollConfiguration)
            paper.scrollConfiguration.zoomScale = scale?[within: paper.zoomRange] ?? paper.scrollConfiguration.zoomScale
            paper.selection = selection
            return paper
        }
    }

    private func retireToolbar() {
        let previous = toolbar.take()
        previous?.delegate = nil
        previous?.view.removeFromSuperview()
        previous?.removeFromParent()
    }

    private func retirePaper() {
        let paper = session.take()?.paper
        paper?.delegate = nil
        paper?.view.removeFromSuperview()
        paper?.removeFromParent()
    }

    // --- [EDITS]

    private func options(of paper: PaperMarkupViewController) -> PaperMarkupCanvas? { session?.paper === paper && !isWriting && reconciliation == nil ? inputs?.options : nil }

    private func editableOptions(of paper: PaperMarkupViewController) -> PaperMarkupCanvas? { isEditable ? options(of: paper) : nil }

    private func commit(_ proposed: PaperMarkup?, from paper: PaperMarkupViewController) {
        switch (session?.accepted, options(of: paper)?.markup, proposed) {
        case (let accepted?, let field?, let proposed?) where proposed != accepted:
            let isAdmitted = isEditable && proposed.id == accepted.id && field.wrappedValue == accepted
            isWriting = true
            field.commit(isAdmitted ? proposed : field.wrappedValue)
            isWriting = false
            session?.accepted = field.wrappedValue
            reconcile(when: paper.markup != field.wrappedValue)
        case (_, _, _): ()
        }
    }

    private func report(_ event: PaperMarkupAdornmentEvent, from paper: PaperMarkupViewController) {
        commit(session.flatMap { session in editableOptions(of: paper)?.onAdornment?(event, session.accepted) }, from: paper)
    }

    private func adornment(_ id: UUID) -> MarkupAdornment? {
        let matches = inputs?.options.adornments?.wrappedValue.filter { $0.id == id } ?? []
        return matches.count == 1 ? matches.first : nil
    }

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) {
        commit(paper.markup, from: paper)
        reconcile(when: paper.markup == nil && options(of: paper) != nil)
    }

    func paperMarkupViewControllerDidBeginDrawing(_ paper: PaperMarkupViewController) { editableOptions(of: paper)?.onBeginDrawing?() }

    func paperMarkupViewControllerDidChangeSelection(_ paper: PaperMarkupViewController) {
        let field = options(of: paper)?.selection
        field?.commit(paper.selection)
        reconcile(when: field.map { $0.wrappedValue != paper.selection } == true)
    }

    func paperMarkupViewControllerDidChangeContentVisibleFrame(_ paper: PaperMarkupViewController) {
        let frame = paper.contentVisibleFrame
        let field = frame.isFiniteNonEmpty ? options(of: paper)?.visibleFrame : nil
        let bound = field == nil ? session?.boundFrame : frame
        session?.boundFrame = bound
        field?.commit(frame)
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didTapAdornmentWithID id: UUID) { report(.tapped(id), from: paper) }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, willUpdateAdornmentWithID id: UUID, toProposedAnchor proposed: MarkupAdornment.Anchor) -> MarkupAdornment.Anchor? {
        let options = adornment(id) == nil ? nil : editableOptions(of: paper)
        return options.flatMap { options in options.adornmentAnchor.map { constrain in constrain(id, proposed) } ?? proposed }
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didUpdateAdornmentWithID id: UUID, toAnchor anchor: MarkupAdornment.Anchor) {
        let previous = editableOptions(of: paper).flatMap { _ in adornment(id) }
        var moved = previous
        moved?.anchor = anchor
        let field = inputs?.options.adornments
        field?.commit(field?.wrappedValue.map { $0.id == id ? moved ?? $0 : $0 } ?? [])
        let accepted = adornment(id)?.anchor
        switch accepted {
        case let accepted? where previous != nil && accepted != previous?.anchor: report(.moved(id, accepted), from: paper)
        case .some, nil: ()
        }
        reconcile(when: accepted != anchor)
    }
}
