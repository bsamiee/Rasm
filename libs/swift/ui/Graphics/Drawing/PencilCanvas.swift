internal import AppKit
internal import CoreGraphics
internal import Foundation
public import Interaction
internal import Motion
public import PencilKit
internal import Pointer
internal import QuartzCore
public import SwiftUI
internal import Windowing

// --- [MODELS] --------------------------------------------------------------------------

private struct DrawingContact<ID: Hashable>: ~Copyable {
    let source: TabletPointerSource
    let drawing: EditableField<ID, PKDrawing>
    let original: PKDrawing
    let undoManager: UndoManager?
    private let startedAt: TimeInterval
    private var lastTimestamp: TimeInterval
    private let widthRange: ClosedRange<CGFloat>
    private let baseAzimuth: CGFloat
    private var stroke: InProgressInkStroke

    init?(
        source: TabletPointerSource,
        drawing: EditableField<ID, PKDrawing>,
        original: PKDrawing,
        undoManager: UndoManager?,
        tool: PKInkingTool,
        first: TabletSample,
        creationDate: Date,
    ) {
        let diameter = tool.width
        let allowed = tool.inkType.validWidthRange
        let toolAzimuth = tool.azimuth
        guard diameter.isFinite, allowed.contains(diameter), toolAzimuth.isFinite,
            var stroke = InProgressInkStroke(ink: tool.ink, creationDate: creationDate)
        else { return nil }
        let widthRange = allowed.lowerBound...diameter
        let baseAzimuth = toolAzimuth.truncatingRemainder(dividingBy: 2 * .pi)
        guard let point = Self.makeStrokePoint(from: first, since: first.timestamp, width: widthRange, baseAzimuth: baseAzimuth),
            stroke.append(actual: CollectionOfOne(point))
        else { return nil }
        self.source = source
        self.drawing = drawing
        self.original = original
        self.undoManager = undoManager
        startedAt = first.timestamp
        lastTimestamp = first.timestamp
        self.widthRange = widthRange
        self.baseAzimuth = baseAzimuth
        self.stroke = stroke
    }

    mutating func append(_ sample: TabletSample) -> Bool {
        guard sample.timestamp >= lastTimestamp,
            let point = Self.makeStrokePoint(from: sample, since: startedAt, width: widthRange, baseAzimuth: baseAzimuth)
        else { return false }
        let changed = stroke.append(actual: CollectionOfOne(point))
        if changed { lastTimestamp = sample.timestamp }
        return changed
    }

    var preview: PKStroke? { stroke.preview }

    consuming func finish() -> PKStroke? { stroke.finish() }

    private static func makeStrokePoint(
        from sample: TabletSample,
        since start: TimeInterval,
        width: ClosedRange<CGFloat>,
        baseAzimuth: CGFloat,
    ) -> ValidatedStrokePoint? {
        guard let location = FinitePoint(sample.location),
            let force = UnitInterval(rawValue: sample.pressure)
        else { return nil }
        let diameter = width.lowerBound.addingProduct(width.upperBound - width.lowerBound, sample.pressure)
        let angle = sample.azimuth ?? baseAzimuth
        return ValidatedStrokePoint(
            location: location,
            timeOffset: max(0, sample.timestamp - start),
            size: CGSize(width: diameter, height: diameter),
            opacity: .one,
            force: force,
            azimuth: angle < 0 ? angle + 2 * .pi : angle,
            altitude: sample.altitude,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class PencilCanvasHostView<ID: Hashable>: NSView {
    // --- [LIFECYCLE]

    private let tabletInputView = TabletInputView()
    private let committedContainerLayer = CALayer()
    private let previewLayer = CAShapeLayer()
    private var committedLayersByStrokeID: [UUID: CAShapeLayer] = [:]

    private var source: EditableField<ID, PKDrawing>?
    private var tool = PKInkingTool(.pen)
    private weak var documentUndo: UndoManager?
    private weak var observedWindow: NSWindow?
    private var windowObserverToken: WindowObservationToken?

    private var committed = PKDrawing()
    private var contact: DrawingContact<ID>?
    private var previewStroke: PKStroke?
    private var previewPacer: FramePacer?
    private var renderActivity: RenderActivity = .active

    override var acceptsFirstResponder: Bool { source != nil }
    override var isFlipped: Bool { true }

    private var editingUndo: UndoManager? { documentUndo ?? undoManager }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureLayers()
        configureTabletInput()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        detachWindowObserver()
        previewPacer?.stop()
    }

    private func configureLayers() {
        let root = layer ?? CALayer()
        root.masksToBounds = true
        committedContainerLayer.masksToBounds = false
        previewLayer.fillColor = nil
        previewLayer.lineCap = .round
        previewLayer.lineJoin = .round
        root.addSublayer(committedContainerLayer)
        root.addSublayer(previewLayer)
        layer = root
    }

    private func configureTabletInput() {
        tabletInputView.isTransparentToHitTesting = false
        addSubview(tabletInputView)
        tabletInputView.onSample = { [weak self] phase, sample in
            self?.handleTabletSample(phase: phase, sample: sample)
        }
        tabletInputView.onProximity = { [weak self] proximity in
            if !proximity.isInkingDevice, self?.contact?.source == .tablet(deviceID: proximity.deviceID) {
                self?.discardContact()
            }
        }
    }

    override func layout() {
        super.layout()
        tabletInputView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        committedContainerLayer.frame = bounds
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    func update(drawing: EditableField<ID, PKDrawing>, current: PKDrawing?, tool: PKInkingTool, environment: EnvironmentValues) {
        let isInputActive = environment.isEnabled && current != nil
        source = isInputActive ? drawing : nil
        tabletInputView.isInputEnabled = isInputActive
        self.tool = tool
        documentUndo = environment.undoManager
        renderActivity = environment.renderActivity
        if source == nil || (contact != nil && (contact?.drawing.id != drawing.id || contact?.undoManager !== editingUndo)) {
            discardContact()
        }
        previewPacer?.updateActivity(renderActivity)
        synchronize(current ?? PKDrawing())
    }

    func detach() {
        discardContact()
        detachWindowObserver()
        tabletInputView.cancelActiveStroke()
        tabletInputView.onSample = nil
        tabletInputView.onProximity = nil
        source = nil
        documentUndo = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if unsafe window !== newWindow {
            detachWindowObserver()
            discardContact()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachWindowObserver()
        updateContentsScale()
    }

    override func viewDidHide() {
        super.viewDidHide()
        discardContact()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { discardContact() }
        return resigned
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    override func cancelOperation(_ sender: Any?) {
        if contact != nil {
            discardContact()
        } else {
            super.cancelOperation(sender)
        }
    }

    // --- [WINDOW_OBSERVER]

    private func attachWindowObserver() {
        detachWindowObserver()
        guard let window = unsafe self.window else { return }
        observedWindow = window
        let observer = WindowObserver.for(window)
        windowObserverToken = observer.addHandler { [weak self] event, state in
            switch event {
                case .resignedKey, .willClose, .miniaturized, .applicationDeactivated:
                    self?.discardContact()
                case .changedBackingProperties, .changedScreen:
                    self?.applyBackingScale(state.backingScaleFactor)
                default:
                    break
            }
        }
    }

    private func detachWindowObserver() {
        if let observedWindow, let windowObserverToken, let observer = WindowObserver.existing(for: observedWindow) {
            observer.removeHandler(windowObserverToken)
        }
        windowObserverToken = nil
        observedWindow = nil
    }

    private func updateContentsScale() {
        let scale = unsafe window?.backingScaleFactor ?? 1.0
        applyBackingScale(scale)
    }

    private func applyBackingScale(_ scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        committedContainerLayer.contentsScale = scale
        previewLayer.contentsScale = scale
        for sublayer in committedLayersByStrokeID.values {
            sublayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    // --- [TABLET_INPUT]

    private func handleTabletSample(phase: TabletSample.Phase, sample: TabletSample?) {
        switch (phase, sample) {
            case (.began, let sample?):
                beginStroke(with: sample)
            case (.changed, let sample?):
                appendSample(sample)
            case (.ended, let sample):
                finishStroke(at: sample)
            case (.cancelled, _):
                discardContact()
            case (.began, nil), (.changed, nil):
                break
        }
    }

    private func beginStroke(with sample: TabletSample) {
        guard let window = unsafe self.window,
            bounds.contains(sample.location),
            window.makeFirstResponder(self),
            unsafe self.window === window,
            let source,
            let drawing = source.value
        else { return }
        synchronize(drawing)
        discardContact()
        contact = DrawingContact(
            source: sample.source,
            drawing: source,
            original: drawing,
            undoManager: editingUndo,
            tool: tool,
            first: sample,
            creationDate: Date(),
        )
        if contact != nil { schedulePreview() }
    }

    private func appendSample(_ sample: TabletSample) {
        guard contact?.append(sample) == true else { return }
        schedulePreview()
    }

    private func finishStroke(at terminal: TabletSample?) {
        guard var active = contact.take() else { return }
        var snapshot = previewPacer?.isPaused == true ? previewStroke : nil
        discardContact()
        let before = active.original
        let drawing = active.drawing
        guard active.undoManager === editingUndo, let source, let visible = source.value else { return }
        guard source.id == drawing.id, visible == before else {
            synchronize(visible)
            return
        }
        if let terminal, active.append(terminal) { snapshot = nil }
        let undo = active.undoManager
        let resolvedStroke = if let snapshot { snapshot } else { active.finish() }
        guard let stroke = resolvedStroke else { return }
        let after = before.appending(PKDrawing(strokes: CollectionOfOne(stroke)))
        Self.replaceDrawing(after, replacing: before, in: drawing, undo: undo)
        guard let latest = self.source, let displayed = latest.value else { return }
        if latest.id == drawing.id, displayed == after, committed == before {
            committed = after
            appendCommittedStrokeLayer(stroke)
        } else {
            synchronize(displayed)
        }
    }

    private func discardContact() {
        contact = nil
        previewPacer?.stop()
        previewPacer = nil
        replacePreview(with: nil)
    }

    // --- [GPU_LAYERS]

    private func schedulePreview() {
        guard !renderActivity.isPaused else {
            replacePreview(with: contact?.preview)
            return
        }
        if let previewPacer, previewPacer.isAttached {
            previewPacer.isPaused = false
        } else {
            let pacer = FramePacer(
                activity: renderActivity,
                preferredFrameRateRange: CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120),
            ) { [weak self] _ in
                self?.refreshPreview()
            }
            previewPacer = pacer
            pacer.attach(to: self)
        }
    }

    private func refreshPreview() {
        previewPacer?.isPaused = true
        replacePreview(with: contact?.preview)
    }

    private func replacePreview(with next: PKStroke?) {
        previewStroke = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let next {
            configureShapeLayer(previewLayer, for: next)
            previewLayer.isHidden = false
        } else {
            previewLayer.path = nil
            previewLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func synchronize(_ edited: PKDrawing) {
        guard edited != committed else { return }
        discardContact()
        committed = edited

        let desiredIDs = Set(edited.strokes.map(\.id))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in committedLayersByStrokeID where !desiredIDs.contains(id) {
            layer.removeFromSuperlayer()
            committedLayersByStrokeID.removeValue(forKey: id)
        }
        for (index, stroke) in edited.strokes.enumerated() {
            let layer: CAShapeLayer
            if let existing = committedLayersByStrokeID[stroke.id] {
                layer = existing
            } else {
                let created = makeShapeLayer(for: stroke)
                committedLayersByStrokeID[stroke.id] = created
                committedContainerLayer.insertSublayer(created, at: UInt32(index))
                layer = created
            }
            configureShapeLayer(layer, for: stroke)
        }
        CATransaction.commit()
    }

    private func appendCommittedStrokeLayer(_ stroke: PKStroke) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let strokeLayer = makeShapeLayer(for: stroke)
        committedLayersByStrokeID[stroke.id] = strokeLayer
        committedContainerLayer.addSublayer(strokeLayer)
        CATransaction.commit()
    }

    private func makeShapeLayer(for stroke: PKStroke) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.contentsScale = layer?.contentsScale ?? 1.0
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        configureShapeLayer(shape, for: stroke)
        return shape
    }

    private func configureShapeLayer(_ shape: CAShapeLayer, for stroke: PKStroke) {
        let rawPath = stroke.path.bezierRepresentation
        var transform = stroke.transform
        let transformedPath = unsafe rawPath.copy(using: &transform) ?? rawPath
        let totals = stroke.path.reduce(into: (width: CGFloat.zero, opacity: CGFloat.zero)) { total, point in
            total.width += point.size.width
            total.opacity += point.opacity
        }
        let pointCount = stroke.path.count
        let averageWidth = pointCount > 0 ? totals.width / CGFloat(pointCount) : 2.0
        let averageOpacity = pointCount > 0 ? totals.opacity / CGFloat(pointCount) : 1.0

        shape.frame = bounds
        shape.path = transformedPath
        shape.strokeColor = stroke.ink.color.cgColor
        shape.lineWidth = max(0.5, averageWidth)
        shape.opacity = Float(min(1, max(0, averageOpacity)))
    }

    // --- [HISTORY]

    private static func replaceDrawing(
        _ next: PKDrawing,
        replacing previous: PKDrawing,
        in drawing: EditableField<ID, PKDrawing>,
        undo: UndoManager?,
    ) {
        guard let applied = drawing.commit(next, replacing: previous), applied != previous, let undo else { return }
        undo.registerUndo(withTarget: undo) { manager in
            Self.replaceDrawing(previous, replacing: applied, in: drawing, undo: manager)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct PencilCanvas<ID: Hashable>: View {
    private let drawing: EditableField<ID, PKDrawing>
    private let tool: PKInkingTool

    public init(drawing: EditableField<ID, PKDrawing>, tool: PKInkingTool = .init(.pen)) {
        self.drawing = drawing
        self.tool = tool
    }

    public var body: some View {
        PencilCanvasSurface(drawing: drawing, current: drawing.value, tool: tool)
            .id(drawing.id)
    }
}

private struct PencilCanvasSurface<ID: Hashable>: NSViewRepresentable {
    let drawing: EditableField<ID, PKDrawing>
    let current: PKDrawing?
    let tool: PKInkingTool

    func makeNSView(context _: Context) -> PencilCanvasHostView<ID> {
        PencilCanvasHostView<ID>()
    }

    func updateNSView(_ view: PencilCanvasHostView<ID>, context: Context) {
        view.update(drawing: drawing, current: current, tool: tool, environment: context.environment)
    }

    static func dismantleNSView(_ view: PencilCanvasHostView<ID>, coordinator _: Void) {
        view.detach()
    }
}
