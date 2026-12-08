import AppKit
import CoreGraphics
import Foundation
public import PaperKit
public import PencilKit
import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private enum DrawingPointer: Equatable {
    case primaryMouse
    case tablet(Int)
}

private struct DrawingSample {
    let location: CGPoint
    let timestamp: TimeInterval
    let pressure: CGFloat
    let azimuth: CGFloat?
    let altitude: CGFloat
    let tabletPosition: SIMD2<Int>?

    func point(since start: TimeInterval, width: ClosedRange<CGFloat>, baseAzimuth: CGFloat) -> PKStrokePoint {
        let diameter = width.lowerBound.addingProduct(width.upperBound - width.lowerBound, pressure)
        let angle = azimuth ?? baseAzimuth
        return PKStrokePoint(
            location: location,
            timeOffset: timestamp - start,
            size: CGSize(width: diameter, height: diameter),
            opacity: 1,
            force: pressure,
            azimuth: angle < 0 ? angle + 2 * .pi : angle,
            altitude: altitude,
        )
    }
}

private struct DrawingContact: ~Copyable {
    let pointer: DrawingPointer
    let drawing: EditableField<PKDrawing>
    let original: PKDrawing
    let undoManager: UndoManager?
    private let startedAt: TimeInterval
    private(set) var last: DrawingSample
    private let width: ClosedRange<CGFloat>
    private let baseAzimuth: CGFloat
    private var stroke: InProgressInkStroke

    init?(
        pointer: DrawingPointer,
        drawing: EditableField<PKDrawing>,
        original: PKDrawing,
        undoManager: UndoManager?,
        tool: PKInkingTool,
        first: DrawingSample,
    ) {
        let diameter = tool.width
        let allowed = tool.inkType.validWidthRange
        let toolAzimuth = tool.azimuth
        guard diameter.isFinite, allowed.contains(diameter), toolAzimuth.isFinite,
            var stroke = InProgressInkStroke(ink: tool.ink, creationDate: .now)
        else { return nil }
        let width = allowed.lowerBound...diameter
        let baseAzimuth = toolAzimuth.truncatingRemainder(dividingBy: 2 * .pi)
        let point = first.point(since: first.timestamp, width: width, baseAzimuth: baseAzimuth)
        guard (try? stroke.append(actual: CollectionOfOne(point))) == true else { return nil }
        self.pointer = pointer
        self.drawing = drawing
        self.original = original
        self.undoManager = undoManager
        startedAt = first.timestamp
        last = first
        self.width = width
        self.baseAzimuth = baseAzimuth
        self.stroke = stroke
    }

    mutating func append(_ sample: DrawingSample) throws(InProgressInkStroke.InputError) -> Bool {
        guard sample.timestamp >= last.timestamp else { throw .decreasingTime }
        let point = sample.point(since: startedAt, width: width, baseAzimuth: baseAzimuth)
        let changed = try stroke.append(actual: CollectionOfOne(point))
        last = sample
        return changed
    }

    var preview: PKStroke? { stroke.preview }

    consuming func finish() -> PKStroke? { stroke.finish() }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class DrawingInputView: NSView {
    // --- [LIFECYCLE]

    private var source: EditableField<PKDrawing>?
    private var tool = PKInkingTool(.pen)
    private weak var documentUndo: UndoManager?
    private var windowResignation: NotificationCenter.ObservationToken?

    override var acceptsFirstResponder: Bool { source != nil }
    override var isFlipped: Bool { true }

    private var editingUndo: UndoManager? { documentUndo ?? undoManager }

    func update(drawing: EditableField<PKDrawing>, current: PKDrawing?, tool: PKInkingTool, environment: EnvironmentValues) {
        source = environment.isEnabled && current != nil ? drawing : nil
        self.tool = tool
        documentUndo = environment.undoManager
        if source == nil || (contact != nil && (contact?.drawing.id != drawing.id || contact?.undoManager !== editingUndo)) {
            discardContact()
        }
        synchronize(current ?? PKDrawing())
    }

    func detach() {
        discardContact()
        nonInkingDevices.removeAll()
        source = nil
        documentUndo = nil
        windowResignation = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if unsafe window !== newWindow {
            windowResignation = nil
            nonInkingDevices.removeAll()
            discardContact()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowResignation = unsafe window.map { window in
            NotificationCenter.default.addObserver(of: window, for: .didResignKey) { [weak self] _ in self?.discardContact() }
        }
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

    // --- [INPUT]

    private var contact: DrawingContact?
    private var nonInkingDevices: Set<Int> = []

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, source != nil, let (pointer, window) = capture(for: event),
            contact == nil || contact?.pointer == pointer,
            pointer == .primaryMouse || event.buttonMask.contains(.penTip),
            let sample = sample(for: event, pointer: pointer),
            bounds.contains(sample.location)
        else {
            super.mouseDown(with: event)
            return
        }
        guard window.makeFirstResponder(self), unsafe self.window === window, let source, let drawing = source.value else { return }
        synchronize(drawing)
        discardContact()
        contact = DrawingContact(pointer: pointer, drawing: source, original: drawing, undoManager: editingUndo, tool: tool, first: sample)
        if contact != nil { schedulePreview() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard event.type == .leftMouseDragged, let (pointer, _) = capture(for: event), pointer == contact?.pointer else {
            super.mouseDragged(with: event)
            return
        }
        append(sample(for: event, pointer: pointer))
    }

    override func tabletPoint(with event: NSEvent) {
        guard event.type == .tabletPoint, let (pointer, _) = capture(for: event),
            pointer == contact?.pointer
        else {
            super.tabletPoint(with: event)
            return
        }
        let sample = sample(for: event, pointer: pointer)
        if !event.buttonMask.contains(.penTip), event.pressure == 0 {
            finish(at: sample)
        } else {
            append(sample)
        }
    }

    override func tabletProximity(with event: NSEvent) {
        defer { super.tabletProximity(with: event) }
        guard event.type == .tabletProximity else { return }
        let device = event.deviceID
        if event.isEnteringProximity, [.eraser, .cursor].contains(event.pointingDeviceType) {
            nonInkingDevices.insert(device)
        } else {
            nonInkingDevices.remove(device)
            if !event.isEnteringProximity, contact?.pointer == .tablet(device) { discardContact() }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard event.type == .leftMouseUp, let (pointer, _) = capture(for: event), pointer == contact?.pointer else {
            super.mouseUp(with: event)
            return
        }
        finish(at: sample(for: event, pointer: pointer))
    }

    override func mouseCancelled(with event: NSEvent) {
        discardContact()
        super.mouseCancelled(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if contact != nil {
            interpretKeyEvents([event])
        } else {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if contact != nil {
            discardContact()
        } else {
            super.cancelOperation(sender)
        }
    }

    private func append(_ sample: DrawingSample?) {
        guard let sample, (try? contact?.append(sample)) == true else { return }
        schedulePreview()
    }

    private func finish(at terminal: DrawingSample?) {
        guard var contact = contact.take() else { return }
        var snapshot = previewLink?.isPaused == true ? preview : nil
        discardContact()
        let before = contact.original
        let drawing = contact.drawing
        guard contact.undoManager === editingUndo, let source, let visible = source.value else { return }
        guard source.id == drawing.id, visible == before else {
            synchronize(visible)
            return
        }
        if let terminal, (try? contact.append(terminal)) == true { snapshot = nil }
        let undo = contact.undoManager
        let completed: PKStroke? = if let snapshot { snapshot } else { contact.finish() }
        guard let stroke = completed else { return }
        let after = before.appending(PKDrawing(strokes: CollectionOfOne(stroke)))
        Self.replaceDrawing(after, replacing: before, in: drawing, undo: undo)
        guard let latest = self.source, let displayed = latest.value else { return }
        if latest.id == drawing.id, displayed == after, committed == before {
            committed = after
            invalidate(stroke.renderBounds)
        } else {
            synchronize(displayed)
        }
    }

    private func discardContact() {
        contact = nil
        previewLink?.invalidate()
        previewLink = nil
        replacePreview(with: nil)
    }

    private func capture(for event: NSEvent) -> (DrawingPointer, NSWindow)? {
        guard let window = unsafe self.window else { return nil }
        switch event.type {
            case .tabletPoint:
                guard event.window == nil || event.window === window else { return nil }
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                guard event.window === window else { return nil }
                switch event.subtype {
                    case .mouseEvent, .touch: return (.primaryMouse, window)
                    case .tabletPoint: break
                    default: return nil
                }
            default:
                return nil
        }
        let device = event.deviceID
        return nonInkingDevices.contains(device) ? nil : (.tablet(device), window)
    }

    private func sample(for event: NSEvent, pointer: DrawingPointer) -> DrawingSample? {
        let timestamp = event.timestamp
        guard timestamp.isFinite, timestamp >= 0 else { return nil }
        let tabletPosition = pointer == .primaryMouse ? nil : SIMD2(event.absoluteX, event.absoluteY)
        let location: CGPoint
        if event.type == .tabletPoint {
            guard let last = contact?.last, last.tabletPosition == tabletPosition else { return nil }
            location = last.location
        } else {
            location = convert(event.locationInWindow, from: nil)
        }
        guard location.x.isFinite, location.y.isFinite else { return nil }
        switch pointer {
            case .primaryMouse:
                return DrawingSample(location: location, timestamp: timestamp, pressure: 1, azimuth: nil, altitude: .pi / 2, tabletPosition: nil)
            case .tablet:
                let tilt = event.tilt
                let force = CGFloat(event.pressure)
                guard tilt.x.isFinite, tilt.y.isFinite, force.isFinite else { return nil }
                let origin = convert(CGPoint.zero, from: nil)
                let tip = convert(CGPoint(x: tilt.x, y: -tilt.y), from: nil)
                let dx = tip.x - origin.x
                let dy = tip.y - origin.y
                guard dx.isFinite, dy.isFinite else { return nil }
                let inclination = min(1, hypot(tilt.x, tilt.y))
                return DrawingSample(
                    location: location,
                    timestamp: timestamp,
                    pressure: max(0, min(1, force)),
                    azimuth: dx == 0 && dy == 0 ? nil : atan2(dy, dx),
                    altitude: (1 - inclination) * .pi / 2,
                    tabletPosition: tabletPosition,
                )
        }
    }

    // --- [DISPLAY]

    private var committed = PKDrawing()
    private var preview: PKStroke?
    private var previewLink: CADisplayLink?

    override func draw(_ dirtyRect: NSRect) {
        guard let window = unsafe self.window, let context = NSGraphicsContext.current?.cgContext else { return }
        let clipped = dirtyRect.intersection(context.boundingBoxOfClipPath).intersection(bounds)
        guard !clipped.isEmpty else { return }
        let scale = window.backingScaleFactor
        var rectangles: UnsafePointer<NSRect>?
        var count = 0
        unsafe getRectsBeingDrawn(&rectangles, count: &count)
        guard count > 0, let rectangles = unsafe rectangles else {
            redraw(CollectionOfOne(clipped), clippedTo: clipped, in: context, scale: scale)
            return
        }
        unsafe redraw(UnsafeBufferPointer(start: rectangles, count: count), clippedTo: clipped, in: context, scale: scale)
    }

    private func redraw(_ dirtyRegions: some Collection<CGRect>, clippedTo clip: CGRect, in context: CGContext, scale: CGFloat) {
        let committedBounds = backingAligned(committed.bounds.intersection(clip))
        let previewBounds = backingAligned((preview?.renderBounds ?? .null).intersection(clip))
        var previewDrawing: PKDrawing?
        var combinedDrawing: PKDrawing?
        for dirtyRegion in dirtyRegions {
            let region = backingAligned(dirtyRegion.intersection(clip))
            guard !region.isEmpty else { continue }
            let committedInk = region.intersection(committedBounds)
            let previewInk = region.intersection(previewBounds)
            let raster: CGRect
            let drawing: PKDrawing
            if let preview, !previewInk.isEmpty {
                let live = previewDrawing ?? PKDrawing(strokes: CollectionOfOne(preview))
                previewDrawing = live
                if committedInk.isEmpty {
                    raster = previewInk
                    drawing = live
                } else {
                    let combined = combinedDrawing ?? committed.appending(live)
                    combinedDrawing = combined
                    raster = committedInk.union(previewInk)
                    drawing = combined
                }
            } else {
                raster = committedInk
                drawing = committed
            }
            if raster != region { context.clear(region) }
            guard !raster.isEmpty else { continue }
            drawing.image(from: raster, scale: scale).draw(
                in: raster,
                from: .zero,
                operation: .copy,
                fraction: 1,
                respectFlipped: true,
                hints: nil,
            )
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    private func schedulePreview() {
        if let previewLink {
            previewLink.isPaused = false
        } else {
            let link = displayLink(target: self, selector: #selector(refreshPreview(_:)))
            previewLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func refreshPreview(_ link: CADisplayLink) {
        link.isPaused = true
        replacePreview(with: contact?.preview)
    }

    private func replacePreview(with next: PKStroke?) {
        let previous = preview?.renderBounds ?? .null
        preview = next
        invalidate(next?.renderBounds ?? .null, replacing: previous)
    }

    private func synchronize(_ edited: PKDrawing) {
        guard edited != committed else { return }
        discardContact()
        let previous = committed.bounds
        committed = edited
        invalidate(edited.bounds, replacing: previous)
    }

    private func invalidate(_ damage: CGRect, replacing previousDamage: CGRect = .null) {
        let region = backingAligned(damage.intersection(bounds))
        let previous = backingAligned(previousDamage.intersection(bounds))
        if !previous.isEmpty, !region.contains(previous) {
            setNeedsDisplay(previous)
            if previous.contains(region) { return }
        }
        if !region.isEmpty { setNeedsDisplay(region) }
    }

    private func backingAligned(_ rect: CGRect) -> CGRect {
        rect.isEmpty ? .null : backingAlignedRect(rect, options: .alignAllEdgesOutward)
    }

    // --- [HISTORY]

    private static func replaceDrawing(
        _ next: PKDrawing,
        replacing previous: PKDrawing,
        in drawing: EditableField<PKDrawing>,
        undo: UndoManager?,
    ) {
        guard let applied = drawing.commit(next, replacing: previous), applied != previous, let undo else { return }
        undo.registerUndo(withTarget: undo) { manager in
            Self.replaceDrawing(previous, replacing: applied, in: drawing, undo: manager)
        }
    }
}

private final class PaperMarkupEditor: NSViewController, @MainActor PaperMarkupViewController.Delegate {
    // --- [HOSTING]

    @MainActor private struct Session {
        let paper: PaperMarkupViewController
        let undo = UndoManager()
        var accepted: PaperMarkup
    }

    private let layout = NSStackView()
    private let toolbar = MarkupToolbarViewController(supportedFeatureSet: .latest)
    private var session: Session?
    private var field: EditableField<PaperMarkup>?
    private var editingEnabled = false
    private var committing = false

    override var undoManager: UndoManager? { editingEnabled ? session?.undo : super.undoManager }

    override func loadView() {
        layout.orientation = .vertical
        layout.distribution = .fill
        layout.spacing = 0
        view = layout
        addChild(toolbar)
        toolbar.view.setContentHuggingPriority(.defaultHigh, for: .vertical)
        layout.addArrangedSubview(toolbar.view)
    }

    func update(field: EditableField<PaperMarkup>, current: PaperMarkup, isEnabled: Bool) {
        loadViewIfNeeded()
        self.field = field
        editingEnabled = isEnabled
        if !committing { synchronize(current) }
    }

    func detach() {
        field = nil
        replace(with: nil)
    }

    private func synchronize(_ markup: PaperMarkup?) {
        guard let session, session.paper.delegate != nil, Self.matches(markup, session.accepted) else {
            replace(with: markup)
            return
        }
        let paper = session.paper
        toolbar.delegate = editingEnabled ? paper : nil
        toolbar.view.isHidden = !editingEnabled
        if paper.isEditable != editingEnabled { paper.isEditable = editingEnabled }
    }

    private func replace(with markup: PaperMarkup?) {
        let previous = session
        let selection: Set<MarkupOrderedSet.ElementID> =
            if let previous, previous.accepted.id == markup?.id {
                previous.paper.selection
            } else {
                []
            }
        session = nil
        toolbar.delegate = nil
        if let previous {
            previous.paper.delegate = nil
            previous.paper.view.removeFromSuperview()
            previous.paper.removeFromParent()
            previous.undo.removeAllActions()
        }
        toolbar.view.isHidden = !editingEnabled || markup == nil
        guard let markup else { return }
        let paper = PaperMarkupViewController(markup: markup, supportedFeatureSet: toolbar.supportedFeatureSet)
        paper.isEditable = editingEnabled
        paper.indirectPointerTouchMode = toolbar.selectedIndirectPointerTouchMode
        paper.drawingTool = toolbar.selectedDrawingTool
        session = Session(paper: paper, accepted: markup)
        addChild(paper)
        let canvas = paper.view
        layout.addArrangedSubview(canvas)
        canvas.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        if !selection.isEmpty, let elements = paper.markup?.subelements {
            paper.selection = selection.filter { id in elements[id] != nil }
        }
        toolbar.delegate = editingEnabled ? paper : nil
        paper.delegate = self
    }

    // --- [EDITS]

    func paperMarkupViewControllerDidChangeMarkup(_ paper: PaperMarkupViewController) {
        guard !committing, let session, session.paper === paper, let field else { return }
        let edited = paper.markup
        guard !Self.matches(edited, session.accepted) else { return }

        committing = true
        defer { committing = false }
        let applied: PaperMarkup? =
            if editingEnabled, paper.isEditable, let edited, edited.id == session.accepted.id, Self.matches(field.value, session.accepted) {
                field.commit(edited, replacing: session.accepted)
            } else {
                nil
            }
        guard self.session?.paper === paper else { return }
        if let applied, Self.matches(edited, applied), Self.matches(paper.markup, applied), Self.matches(self.field?.value, applied) {
            self.session?.accepted = applied
            if paper.isEditable == editingEnabled { return }
        } else {
            paper.delegate = nil
            toolbar.delegate = nil
        }
        Task { @MainActor [weak self, weak paper] in
            guard let self, let paper, self.session?.paper === paper else { return }
            synchronize(self.field?.value)
        }
    }

    private static func matches(_ candidate: PaperMarkup?, _ expected: PaperMarkup) -> Bool {
        candidate?.id == expected.id && candidate == expected
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DrawingCanvas: View {
    private enum Source {
        case drawing(EditableField<PKDrawing>, PKInkingTool)
        case markup(EditableField<PaperMarkup>)
    }

    private let source: Source

    public init(
        drawing: EditableField<PKDrawing>,
        tool: PKInkingTool = .init(.pen),
    ) {
        source = .drawing(drawing, tool)
    }

    public init(markup: EditableField<PaperMarkup>) {
        source = .markup(markup)
    }

    public var body: some View {
        switch source {
            case .drawing(let drawing, let tool):
                DrawingSurface(drawing: drawing, current: drawing.value, tool: tool)
                    .id(drawing.id)
            case .markup(let markup):
                if let current = markup.value {
                    PaperMarkupSurface(markup: markup, current: current)
                        .id(markup.id)
                        .id(current.id)
                }
        }
    }
}

private struct PaperMarkupSurface: NSViewControllerRepresentable {
    let markup: EditableField<PaperMarkup>
    let current: PaperMarkup

    func makeNSViewController(context: Context) -> PaperMarkupEditor {
        let controller = PaperMarkupEditor(nibName: nil, bundle: nil)
        updateNSViewController(controller, context: context)
        return controller
    }

    func updateNSViewController(_ controller: PaperMarkupEditor, context: Context) {
        controller.update(field: markup, current: current, isEnabled: context.environment.isEnabled)
    }

    static func dismantleNSViewController(_ controller: PaperMarkupEditor, coordinator _: Void) {
        controller.detach()
    }
}

private struct DrawingSurface: NSViewRepresentable {
    let drawing: EditableField<PKDrawing>
    let current: PKDrawing?
    let tool: PKInkingTool

    func makeNSView(context _: Context) -> DrawingInputView {
        let view = DrawingInputView()
        view.clipsToBounds = true
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .duringViewResize
        return view
    }

    func updateNSView(_ view: DrawingInputView, context: Context) {
        view.update(drawing: drawing, current: current, tool: tool, environment: context.environment)
    }

    static func dismantleNSView(_ view: DrawingInputView, coordinator _: Void) {
        view.detach()
    }
}
