internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import Interface
internal import MemberwiseInit
internal import OrderedCollections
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
    @Init(.public, default: VerticalEdge.top) fileprivate let toolbarPlacement: VerticalEdge?
    @Init(.public) private let label: Text?
    @Init(.public) private let zoomRange: ClosedRange<CGFloat>?
    @Init(.public) let selection: Binding<Set<MarkupOrderedSet.ElementID>>?
    @Init(.public) let visibleFrame: Binding<CGRect>?
    @Init(.public) let adornments: Binding<[MarkupAdornment]>?
    @Init(.public) let adornmentAnchor: (@MainActor (UUID, MarkupAdornment.Anchor) -> MarkupAdornment.Anchor?)?
    @Init(.public) let onAdornment: (@MainActor (PaperMarkupAdornmentEvent, PaperMarkup) -> PaperMarkup?)?
    @Init(.public) let onBeginDrawing: (@MainActor () -> Void)?

    fileprivate var validZoomRange: ClosedRange<CGFloat>? { zoomRange.flatMap { $0.lowerBound > 0 && $0.upperBound.isFinite ? $0 : nil } }

    fileprivate var supportedFeatures: FeatureSet {
        var supported = features ?? .latest
        let standard = FeatureSet.latest.colorMaximumLinearExposure
        let limits = [features?.colorMaximumLinearExposure, maximumLinearExposure].lazy.compactMap(\.self).filter(\.isFinite)
        supported.colorMaximumLinearExposure = max(standard, limits.min() ?? standard)
        return supported
    }

    public var body: some View { PaperMarkupSurface(configuration: self).accessibilityLabel(label ?? Text("Markup", bundle: .module)).observeWindow() }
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

    @MainActor private final class Session {
        let paper: PaperMarkupViewController
        let toolbar: MarkupToolbarViewController
        let defaultZoomRange: ClosedRange<CGFloat>
        let undo: UndoManager
        var accepted: PaperMarkup
        var suspended = false
        var boundSelection: Set<MarkupOrderedSet.ElementID>?
        var boundFrame: CGRect?
        var request: Destination?
        var staleSelection: Set<MarkupOrderedSet.ElementID>?

        init(_ markup: PaperMarkup, features: FeatureSet, replacing previous: Session?) {
            accepted = markup
            let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: features)
            self.paper = paper
            paper.view.wantsLayer = true
            defaultZoomRange = paper.zoomRange
            toolbar = MarkupToolbarViewController(supportedFeatureSet: features)
            undo = previous?.undo ?? UndoManager()
            boundFrame = previous?.boundFrame
            request = previous?.destination
            switch previous?.paper.drawingTool {
            case let ink as PKInkingTool where !features.inks.contains(ink.inkType): ()
            case let tool? where features.contains(.drawing): toolbar.selectedDrawingTool = tool
            default: ()
            }
            let mode = previous?.paper.indirectPointerTouchMode
            toolbar.assign(toolbar.indirectPointerTouchModes.first { $0 == mode }, to: \.selectedIndirectPointerTouchMode)
            paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
            paper.drawingTool = toolbar.selectedDrawingTool
        }

        var destination: Destination? {
            lazy var frame = paper.contentVisibleFrame
            return request ?? (frame.isFiniteNonEmpty ? .restore(frame) : nil)
        }

        func detach() {
            paper.delegate = nil
            toolbar.delegate = nil
            paper.viewIfLoaded?.removeFromSuperview()
            paper.removeFromParent()
            toolbar.viewIfLoaded?.removeFromSuperview()
            toolbar.removeFromParent()
        }

        func reveal() {
            switch paper.view.bounds.isFiniteNonEmpty ? request.take() : nil {
            case .reveal(let frame, let animated)?: paper.setContentVisibleFrame(frame, animated: animated)
            case .restore(let frame)?: paper.assign(frame, to: \.contentVisibleFrame)
            case nil: ()
            }
        }
    }

    private let layout = NSStackView()
    private var inputs: (options: PaperMarkupCanvas, headroom: CGFloat, glides: Bool)?
    private var session: Session?
    private var reconciliation: Task<Void, any Error>?
    private weak var documentUndo: UndoManager?
    private var isEditable = false
    private var isWriting = false

    override var undoManager: UndoManager? { isEditable ? documentUndo ?? session?.undo : super.undoManager }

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
        switch session {
        case let active? where !isWriting && active.request != nil && current(active): active.reveal()
        case .some, nil: ()
        }
    }

    func update(_ options: PaperMarkupCanvas, environment: EnvironmentValues, transaction: Transaction) {
        reconciliation.take()?.cancel()
        session?.suspended = true
        loadViewIfNeeded()
        let glides = transaction.animation != nil && !transaction.disablesAnimations && environment.motionPolicy.permitsMotion
        (inputs, documentUndo, isEditable) = ((options, environment.windowObserver?.screenHeadroom ?? 1, glides), environment.undoManager, environment.isEnabled)
        synchronize()
    }

    func detach() {
        reconciliation.take()?.cancel()
        inputs = nil
        documentUndo = nil
        isEditable = false
        session.take()?.detach()
    }

    // --- [HOSTING]

    private func reconcile(when stale: Bool = true) {
        switch reconciliation {
        case nil where stale && inputs != nil:
            reconciliation = Task.queued { [weak self] in
                self?.reconciliation = nil
                self?.synchronize(correctingSelection: true)
            }
        case nil, .some: ()
        }
    }

    private func synchronize(correctingSelection: Bool = false) {
        switch inputs {
        case let inputs? where !isWriting:
            isWriting = true
            defer { isWriting = false }
            let options = inputs.options
            let document = options.markup.wrappedValue
            let active = install(document, options: options)
            switch session {
            case let held? where held === active && reconciliation == nil && document.matches(options.markup.wrappedValue):
                active.suspended = false
                configure(active, document: document, options: options, glides: inputs.glides, correctingSelection: correctingSelection)
                updateDisplay()
            case .some, nil: reconcile()
            }
        case .some: reconcile()
        case nil: ()
        }
    }

    private func install(_ markup: PaperMarkup, options: PaperMarkupCanvas) -> Session {
        let features = options.supportedFeatures
        let retained = session.flatMap { $0.accepted.id == markup.id ? $0 : nil }
        switch retained {
        case let held? where held.paper.supportedFeatureSet == features: return held
        default:
            let previous = retained.map { (scale: $0.paper.scrollConfiguration.zoomScale, selection: $0.paper.selection) }
            let active = Session(markup, features: features, replacing: retained)
            session.take()?.detach()
            session = active
            let paper = active.paper
            addChild(active.toolbar)
            addChild(paper)
            layout.addArrangedSubview(paper.view)
            paper.view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
            paper.assign(options.validZoomRange, to: \.zoomRange)
            options.configureInitialScroll?(paper.scrollConfiguration)
            switch previous {
            case let previous? where current(active):
                paper.scrollConfiguration.zoomScale = previous.scale[within: paper.zoomRange]
                paper.assign(markup.selection(in: previous.selection), to: \.selection)
            case .some, nil: ()
            }
            return active
        }
    }

    private func configure(_ active: Session, document: PaperMarkup, options: PaperMarkupCanvas, glides: Bool, correctingSelection: Bool) {
        let (paper, toolbar) = (active.paper, active.toolbar)
        active.boundSelection = options.selection?.wrappedValue
        let requested = active.boundSelection ?? paper.selection
        let selection = document.selection(in: requested)
        paper.assign(options.validZoomRange ?? active.defaultZoomRange, to: \.zoomRange)
        switch paper.markup {
        case let shown? where document.matches(shown): ()
        case let shown:
            let scale = paper.scrollConfiguration.zoomScale
            let destination = active.destination
            switch shown {
            case let shown? where !active.accepted.matches(shown): paper.markup = nil
            case .some, nil: ()
            }
            paper.markup = document
            paper.scrollConfiguration.zoomScale = scale[within: paper.zoomRange]
            active.request = destination
        }
        active.accepted = document
        paper.assign(selection, to: \.selection)
        paper.assign(options.adornments?.wrappedValue.unambiguous ?? [], to: \.adornments)
        paper.assign(isEditable, to: \.isEditable)
        paper.delegate = self
        let frame = options.visibleFrame?.wrappedValue
        switch (frame, active.request) {
        case (let frame?, _) where frame.isFiniteNonEmpty && frame != active.boundFrame: active.request = .reveal(frame, animated: glides)
        case (_, .reveal) where frame?.isFiniteNonEmpty != true: active.request = nil
        default: ()
        }
        active.boundFrame = frame
        let edge = isEditable ? options.toolbarPlacement : nil
        toolbar.delegate = edge == nil ? nil : paper
        switch edge {
        case let edge? where (edge == .top ? layout.arrangedSubviews.first : layout.arrangedSubviews.last) !== toolbar.view:
            toolbar.view.setContentHuggingPriority(.defaultHigh, for: .vertical)
            layout.insertArrangedSubview(toolbar.view, at: edge == .top ? 0 : 1)
        case nil: toolbar.viewIfLoaded?.removeFromSuperview()
        case .some: ()
        }
        active.reveal()
        switch options.selection {
        case let field? where requested != selection && requested != active.staleSelection && correctingSelection && current(active):
            field.commit(selection)
            let held = field.wrappedValue
            active.boundSelection = held
            active.staleSelection = held == selection ? nil : held
            reconcile(when: !current(active) || held != requested && held != selection)
        case .some where requested != selection: reconcile(when: requested != active.staleSelection)
        case .some, nil: active.staleSelection = nil
        }
    }

    private func updateDisplay() {
        let headroom = inputs?.headroom ?? 1
        let exposure = session?.paper.supportedFeatureSet.colorMaximumLinearExposure ?? 1
        let range: CALayer.DynamicRange = headroom.isFinite && min(headroom, exposure) > 1 ? .high : .standard
        CATransaction.withoutActions {
            layout.layer?.assign(range, to: \.preferredDynamicRange)
            session?.paper.viewIfLoaded?.layer?.assign(range, to: \.preferredDynamicRange)
            session?.toolbar.viewIfLoaded?.layer?.assign(range, to: \.preferredDynamicRange)
        }
    }

    // --- [EDITS]

    private func current(_ active: Session, proposing: Bool = false) -> Bool {
        let document = inputs?.options.markup.wrappedValue
        return active === session && !active.suspended && active.accepted.matches(document) && (proposing || active.accepted.matches(active.paper.markup))
    }

    @discardableResult private func receive<Reply>(_ paper: PaperMarkupViewController, editing: Bool = false, proposing: Bool = false, _ perform: (Session, PaperMarkupCanvas) -> Reply) -> Reply? {
        switch (session, inputs?.options) {
        case (let active?, let options?) where active.paper === paper && !isWriting && !active.suspended:
            isWriting = true
            defer { isWriting = false }
            let allowed = (!editing || isEditable && paper.isEditable) && current(active, proposing: proposing)
            let reply = allowed ? perform(active, options) : nil
            let valid = current(active)
            active.suspended = active.suspended || !valid && (allowed || proposing)
            reconcile(when: !valid)
            return valid ? reply : nil
        default: return nil
        }
    }

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) {
        receive(paper, editing: true, proposing: true) { active, options in commit(paper.markup, to: options.markup, in: active) }
    }

    private func commit(_ proposed: PaperMarkup?, to field: Binding<PaperMarkup>, in active: Session) {
        switch proposed {
        case let proposal? where proposal.id == active.accepted.id && proposal != active.accepted:
            field.commit(proposal)
            let held = field.wrappedValue
            switch session {
            case let live? where live === active && !active.suspended && held.id == active.accepted.id && held.matches(active.paper.markup): active.accepted = held
            case .some, nil: ()
            }
        case .some, nil: ()
        }
    }

    func paperMarkupViewControllerDidBeginDrawing(_ paper: PaperMarkupViewController) { receive(paper, editing: true) { _, options in options.onBeginDrawing?() } }

    private func publish<Value: Equatable>(_ value: Value, to field: Binding<Value>?, in active: Session, tracking key: ReferenceWritableKeyPath<Session, Value?>) {
        switch field {
        case let field? where field.wrappedValue == active[keyPath: key]:
            active[keyPath: key] = value
            field.commit(value)
            reconcile(when: field.wrappedValue != value)
        case .some: reconcile()
        case nil: ()
        }
    }

    func paperMarkupViewControllerDidChangeSelection(_ paper: PaperMarkupViewController) {
        receive(paper) { active, options in
            let selection = active.accepted.selection(in: paper.selection)
            publish(selection, to: options.selection, in: active, tracking: \.boundSelection)
            reconcile(when: selection != paper.selection)
        }
    }

    func paperMarkupViewControllerDidChangeContentVisibleFrame(_ paper: PaperMarkupViewController) {
        receive(paper) { active, options in
            switch paper.contentVisibleFrame {
            case let frame where active.request == nil && frame.isFiniteNonEmpty: publish(frame, to: options.visibleFrame, in: active, tracking: \.boundFrame)
            default: ()
            }
        }
    }

    // --- [ADORNMENTS]

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didTapAdornmentWithID id: UUID) { report(id, from: paper) }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, willUpdateAdornmentWithID id: UUID, toProposedAnchor proposed: MarkupAdornment.Anchor) -> MarkupAdornment.Anchor? {
        receive(paper, editing: true) { _, options -> MarkupAdornment.Anchor? in
            let field = options.adornments
            defer { reconcile(when: (field?.wrappedValue.unambiguous ?? []) != paper.adornments) }
            switch field?.wrappedValue.unique(id) {
            case let original? where original == paper.adornments.unique(id):
                let answer = options.adornmentAnchor.map { constrain in constrain(id, proposed) } ?? proposed
                return field?.wrappedValue.unique(id) == original && paper.adornments.unique(id) == original ? answer : nil
            case .some, nil: return nil
            }
        } ?? nil
    }

    func paperMarkupViewController(_ paper: PaperMarkupViewController, didUpdateAdornmentWithID id: UUID, toAnchor anchor: MarkupAdornment.Anchor) { report(id, from: paper, movingTo: anchor) }

    private func report(_ id: UUID, from paper: PaperMarkupViewController, movingTo anchor: MarkupAdornment.Anchor? = nil) {
        receive(paper, editing: true) { active, options in
            let field = options.adornments
            defer { reconcile(when: (field?.wrappedValue.unambiguous ?? []) != paper.adornments) }
            var pins = field?.wrappedValue ?? []
            switch (field, pins.uniqueIndex(id), paper.adornments.unique(id)) {
            case (let field?, let index?, let shown?):
                let original = pins[index]
                var moved = original
                moved.anchor = anchor ?? original.anchor
                let accepted: (pin: MarkupAdornment, event: PaperMarkupAdornmentEvent)?
                switch anchor {
                case .some where moved != original && (shown == original || shown == moved):
                    pins[index] = moved
                    field.commit(pins)
                    accepted = field.wrappedValue.unique(id).flatMap { pin in pin.anchor == original.anchor ? nil : (pin, .moved(id, pin.anchor)) }
                case nil where original == shown: accepted = (original, .tapped(id))
                default: accepted = nil
                }
                switch (accepted, options.onAdornment) {
                case (let edit?, let action?) where current(active) && paper.adornments.unique(id) == shown:
                    let proposal = action(edit.event, active.accepted)
                    let retained = current(active) && field.wrappedValue.unique(id) == edit.pin && paper.adornments.unique(id) == shown
                    commit(retained ? proposal : nil, to: options.markup, in: active)
                default: ()
                }
            default: ()
            }
        }
    }
}

extension [MarkupAdornment] {
    fileprivate var unambiguous: Self { OrderedDictionary(grouping: self, by: \.id).values.compactMap { $0.count == 1 ? $0.first : nil } }

    fileprivate func uniqueIndex(_ id: UUID) -> Index? { firstIndex { $0.id == id }.flatMap { index in self[(index + 1)...].contains { $0.id == id } ? nil : index } }

    fileprivate func unique(_ id: UUID) -> MarkupAdornment? { uniqueIndex(id).map { self[$0] } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PaperMarkup {
    fileprivate func matches(_ other: PaperMarkup?) -> Bool { id == other?.id && self == other }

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
