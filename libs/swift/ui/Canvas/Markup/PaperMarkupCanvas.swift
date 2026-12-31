internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Encoding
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

    fileprivate var supportedFeatures: FeatureSet {
        var supported = features ?? .latest
        let limits = [features?.colorMaximumLinearExposure, maximumLinearExposure].compactMap(\.self).filter(\.isFinite)
        supported.colorMaximumLinearExposure = max(1, limits.min() ?? 1)
        return supported
    }

    public var body: some View { PaperMarkupSurface(configuration: self).accessibilityLabel(Text("Markup", bundle: .module)).observeWindow() }
}

private struct PaperMarkupSurface: NSViewControllerRepresentable {
    let configuration: PaperMarkupCanvas

    func makeNSViewController(context _: Context) -> PaperMarkupEditor { PaperMarkupEditor() }

    func updateNSViewController(_ controller: PaperMarkupEditor, context: Context) { controller.update(configuration, environment: context.environment, transaction: context.transaction) }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor, coordinator _: Void) { controller.detach() }
}

final class PaperMarkupEditor: NSViewController, @MainActor PaperMarkupViewController.Delegate {
    private enum Destination {
        case restore(CGRect)
        case reveal(CGRect, animated: Bool)
    }

    private struct Session {
        let paper: PaperMarkupViewController
        let defaultZoomRange: ClosedRange<CGFloat>
        var accepted: PaperMarkup
        var boundFrame: CGRect?
        var request: Destination?
        var restoring = false
        var staleSelection: Set<MarkupOrderedSet.ElementID>?
    }

    private let layout = NSStackView()
    private let localUndo = UndoManager()
    private var inputs: (options: PaperMarkupCanvas, headroom: CGFloat, glides: Bool)?
    private var toolbar: MarkupToolbarViewController?
    private var session: Session?
    private var reconciliation: Task<Void, any Error>?
    private weak var documentUndo: UndoManager?
    private var isEditable = false
    private var isWriting = false
    private var generation = 0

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
        updateDisplay()
        reveal()
    }

    func update(_ options: PaperMarkupCanvas, environment: EnvironmentValues, transaction: Transaction) {
        supersede()
        loadViewIfNeeded()
        let glides = transaction.animation != nil && !transaction.disablesAnimations && environment.motionPolicy.permitsMotion
        (inputs, documentUndo, isEditable) = ((options, environment.windowObserver?.screenHeadroom ?? 1, glides), environment.undoManager, environment.isEnabled)
        synchronize(at: generation)
    }

    func detach() {
        supersede()
        inputs = nil
        documentUndo = nil
        isEditable = false
        retirePaper()
        retireToolbar()
        localUndo.removeAllActions()
    }

    private func supersede() {
        generation += 1
        reconciliation.take()?.cancel()
        session?.staleSelection = nil
    }

    // --- [HOSTING]

    private func synchronize(at initial: Int) {
        switch inputs {
        case _ where generation != initial: ()
        case let inputs? where !isWriting:
            isWriting = true
            let options = inputs.options
            let markup = options.markup.wrappedValue
            let toolbar = fittedToolbar(for: options.supportedFeatures, retaining: session?.accepted.id == markup.id ? session?.paper : nil)
            let paper = fittedPaper(for: markup, using: toolbar, options: options)
            switch session {
            case let held? where held.paper === paper && generation == initial && options.markup.wrappedValue == markup:
                configure(paper, for: markup, options: options, glides: inputs.glides)
                toolbar.delegate = isEditable ? paper : nil
                toolbar.view.isHidden = !isEditable
                updateDisplay()
                reveal()
            case .some, nil: reconcile()
            }
            isWriting = false
        case .some: reconcile()
        case nil: ()
        }
    }

    private func updateDisplay() {
        let headroom = inputs?.headroom ?? 1
        let exposure = session?.paper.supportedFeatureSet.colorMaximumLinearExposure ?? 1
        let range: CALayer.DynamicRange = headroom.isFinite && headroom > 1 && exposure > 1 ? .high : .standard
        let layers = [layout.layer, session?.paper.view.layer, toolbar?.view.layer].compactMap(\.self).filter { $0.preferredDynamicRange != range }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.forEach { $0.preferredDynamicRange = range }
        CATransaction.commit()
    }

    private func reconcile(when stale: Bool = true) {
        switch reconciliation {
        case nil where stale && inputs != nil:
            reconciliation = Task { [weak self, generation] in
                try Task.checkCancellation()
                self?.reconciliation = nil
                self?.correctSelection()
                self?.synchronize(at: generation)
            }
        case nil, .some: ()
        }
    }

    private func correctSelection() {
        switch (session, inputs?.options.selection) {
        case (let held?, let field?) where held.staleSelection == field.wrappedValue && held.accepted == inputs?.options.markup.wrappedValue:
            field.commit(held.accepted.selection(in: field.wrappedValue))
        default: ()
        }
    }

    private func reconcile(_ paper: PaperMarkupViewController, after initial: Int, when stale: @autoclosure () -> Bool = false) {
        reconcile(when: initial == generation && session?.paper === paper && !isWriting && (options(of: paper) == nil || stale()))
    }

    private func configure(_ paper: PaperMarkupViewController, for markup: PaperMarkup, options: PaperMarkupCanvas, glides: Bool) {
        func assign<Value: Equatable>(_ value: Value, to field: ReferenceWritableKeyPath<PaperMarkupViewController, Value>) {
            switch value {
            case paper[keyPath: field]: ()
            default: paper[keyPath: field] = value
            }
        }
        let requested = options.selection?.wrappedValue ?? paper.selection
        let selection = markup.selection(in: requested)
        assign(markup, to: \.markup)
        assign(selection, to: \.selection)
        assign(options.validZoomRange ?? session?.defaultZoomRange ?? paper.zoomRange, to: \.zoomRange)
        assign(options.adornments?.wrappedValue ?? [], to: \.adornments)
        assign(isEditable, to: \.isEditable)
        session?.accepted = markup
        session?.restoring = false
        paper.delegate = self
        let stale = options.selection != nil && requested != selection ? requested : nil
        reconcile(when: stale != nil && stale != session?.staleSelection)
        session?.staleSelection = stale
        switch (options.visibleFrame?.wrappedValue).flatMap({ $0.isFiniteNonEmpty ? $0 : nil }) {
        case let frame? where frame != session?.boundFrame:
            session?.boundFrame = frame
            session?.request = .reveal(frame, animated: glides)
        case nil:
            session?.boundFrame = nil
            switch session?.request {
            case .reveal: session?.request = nil
            case .restore, nil: ()
            }
        case .some: ()
        }
    }

    private func reveal() {
        switch session {
        case let current? where current.request != nil && current.paper.view.bounds.isFiniteNonEmpty:
            session?.request = nil
            switch current.request {
            case .reveal(let frame, let animated): current.paper.setContentVisibleFrame(frame, animated: animated)
            case .restore(let frame): current.paper.contentVisibleFrame = frame
            case nil: ()
            }
        case .some, nil: ()
        }
    }

    private func fittedToolbar(for features: FeatureSet, retaining previous: PaperMarkupViewController?) -> MarkupToolbarViewController {
        switch toolbar {
        case let current? where current.supportedFeatureSet == features: return current
        case .some, nil:
            retireToolbar()
            let replacement = MarkupToolbarViewController(supportedFeatureSet: features)
            let (tool, mode) = (previous?.drawingTool, previous?.indirectPointerTouchMode)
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
            (previous == nil ? localUndo : nil)?.removeAllActions()
            let (selection, scale) = (previous?.selection ?? [], previous?.scrollConfiguration.zoomScale)
            let destination = held?.request ?? (previous?.contentVisibleFrame).flatMap { $0.isFiniteNonEmpty ? Destination.restore($0) : nil }
            retirePaper()
            let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: toolbar.supportedFeatureSet)
            paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
            paper.drawingTool = toolbar.selectedDrawingTool
            paper.view.wantsLayer = true
            addChild(paper)
            layout.addArrangedSubview(paper.view)
            paper.view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
            session = Session(paper: paper, defaultZoomRange: paper.zoomRange, accepted: markup, boundFrame: held?.boundFrame, request: destination)
            paper.zoomRange = options.validZoomRange ?? paper.zoomRange
            let initial = generation
            options.configureInitialScroll?(paper.scrollConfiguration)
            switch scale {
            case let scale? where generation == initial && session?.paper === paper && options.markup.wrappedValue == markup:
                paper.scrollConfiguration.zoomScale = scale[within: paper.zoomRange]
                paper.selection = markup.selection(in: selection)
            case .some, nil: ()
            }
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

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) { commit(paper.markup, from: paper, at: generation) }

    func paperMarkupViewControllerDidBeginDrawing(_ paper: PaperMarkupViewController) {
        let initial = generation
        editableOptions(of: paper)?.onBeginDrawing?()
        reconcile(paper, after: initial)
    }

    func paperMarkupViewControllerDidChangeSelection(_ paper: PaperMarkupViewController) {
        switch options(of: paper) {
        case let options?:
            let initial = generation
            let selection = options.markup.wrappedValue.selection(in: paper.selection)
            options.selection?.commit(selection)
            reconcile(paper, after: initial, when: (options.selection?.wrappedValue ?? selection) != paper.selection)
        case nil: ()
        }
    }

    func paperMarkupViewControllerDidChangeContentVisibleFrame(_ paper: PaperMarkupViewController) {
        let frame = paper.contentVisibleFrame
        switch options(of: paper) {
        case let options? where frame.isFiniteNonEmpty:
            let initial = generation
            session?.request = nil
            session?.boundFrame = options.visibleFrame.map { _ in frame }
            options.visibleFrame?.commit(frame)
            reconcile(paper, after: initial, when: (options.visibleFrame?.wrappedValue ?? frame) != frame)
        case .some, nil: ()
        }
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didTapAdornmentWithID id: UUID) { report(.tapped(id), from: paper, at: generation) }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, willUpdateAdornmentWithID id: UUID, toProposedAnchor proposed: MarkupAdornment.Anchor) -> MarkupAdornment.Anchor? {
        let initial = generation
        return editableOptions(of: paper).flatMap { options in
            options.adornments?.wrappedValue.unique(id).flatMap { original in
                let answer = options.adornmentAnchor.map { constrain in constrain(id, proposed) } ?? proposed
                reconcile(paper, after: initial)
                return generation == initial && editableOptions(of: paper)?.adornments?.wrappedValue.unique(id) == original ? answer : nil
            }
        }
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didUpdateAdornmentWithID id: UUID, toAnchor anchor: MarkupAdornment.Anchor) {
        let initial = generation
        let field = editableOptions(of: paper)?.adornments
        var pins = field?.wrappedValue ?? []
        switch pins.uniqueIndex(id) {
        case let index? where initial == generation:
            let previous = pins[index].anchor
            pins[index].anchor = anchor
            field?.commit(pins)
            let held = initial == generation ? editableOptions(of: paper)?.adornments?.wrappedValue : nil
            switch held?.unique(id)?.anchor {
            case let accepted? where accepted != previous: report(.moved(id, accepted), from: paper, at: initial)
            case nil, .some: ()
            }
            reconcile(paper, after: initial, when: field?.wrappedValue != paper.adornments)
        case nil, .some: reconcile(when: session?.paper === paper && !isWriting)
        }
    }

    private func options(of paper: PaperMarkupViewController) -> PaperMarkupCanvas? {
        session?.paper === paper && !isWriting && inputs?.options.markup.wrappedValue == session?.accepted ? inputs?.options : nil
    }

    private func editableOptions(of paper: PaperMarkupViewController) -> PaperMarkupCanvas? { isEditable && paper.markup == session?.accepted ? options(of: paper) : nil }

    private func commit(_ proposed: PaperMarkup?, from paper: PaperMarkupViewController, at initial: Int) {
        switch (session, options(of: paper)?.markup, proposed) {
        case (let current?, let field?, let proposed?) where initial == generation && isEditable && proposed.id == current.accepted.id && proposed != current.accepted && !current.restoring:
            isWriting = true
            field.commit(proposed)
            isWriting = false
            let held = field.wrappedValue
            switch session {
            case let live? where generation == initial && live.paper === paper && held.id == current.accepted.id: session?.accepted = held
            case .some, nil: ()
            }
        default: ()
        }
        switch session {
        case let live? where initial == generation && live.paper === paper && !isWriting:
            let stale = live.accepted != paper.markup || live.accepted != inputs?.options.markup.wrappedValue
            session?.restoring = stale
            reconcile(when: stale)
        case .some, nil: ()
        }
    }

    private func report(_ event: PaperMarkupAdornmentEvent, from paper: PaperMarkupViewController, at initial: Int) {
        let options = initial == generation ? editableOptions(of: paper) : nil
        let proposed = session.flatMap { options?.onAdornment?(event, $0.accepted) }
        commit(proposed, from: paper, at: initial)
    }
}

extension [MarkupAdornment] {
    fileprivate func uniqueIndex(_ id: UUID) -> Index? { firstIndex { $0.id == id }.flatMap { index in self[(index + 1)...].contains { $0.id == id } ? nil : index } }

    fileprivate func unique(_ id: UUID) -> MarkupAdornment? { uniqueIndex(id).map { self[$0] } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PaperMarkup {
    fileprivate func selection(in requested: Set<MarkupOrderedSet.ElementID>) -> Set<MarkupOrderedSet.ElementID> { requested.filter { subelements[$0] != nil } }

    public init(drawing: PKDrawing, bounds: CGRect) {
        self.init(bounds: bounds)
        subelements.append(contentsOf: drawing.strokes.lazy.map { stroke in stroke as any Markup })
    }
}

extension PKDrawing {
    public init?(paperMarkup: PaperMarkup) {
        do throws(MarkupError) {
            try MarkupError.require(paperMarkup.backgroundColor == nil, .incorrectFormat)
            let elements = paperMarkup.subelements
            let strokes = try elements.ids.map { element throws(MarkupError) -> PKStroke in
                switch element {
                case .stroke(let id):
                    let stroke = try MarkupError.require(elements[id], or: .malformedData)
                    return PKStroke(
                        ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed, id: id, renderGroupID: stroke.renderGroupID,
                        renderState: stroke.renderState)
                default: throw .incorrectFormat
                }
            }
            self.init(strokes: strokes)
        } catch { return nil }
    }
}
