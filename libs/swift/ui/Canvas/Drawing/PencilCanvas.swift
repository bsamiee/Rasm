internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import Effects
internal import Foundation
public import Interaction
@unsafe @preconcurrency internal import Metal
internal import MetalPipeline
internal import Motion
public import PencilKit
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
    // --- [STATE]

    private let tabletInputView = TabletInputView()
    private let metalSurface: MetalSurfaceView<EmptySurfaceState>
    private let livePreviewLayer = CALayer()
    private var backingTexture: (any MTLTexture)?
    private var bakeTask: Task<Void, Never>?
    private var bakeGeneration: UInt64 = 0

    private var source: EditableField<ID, PKDrawing>?
    private var tool = PKInkingTool(.pen)
    private weak var documentUndo: UndoManager?
    private weak var observedWindow: NSWindow?
    private var windowObserverToken: WindowObservationToken?

    private var committed = PKDrawing()
    private var contact: DrawingContact<ID>?
    private var previewPacer: FramePacer?
    private var renderActivity: RenderActivity = .active
    private var isDarkAppearance = false
    private var backingScale: CGFloat = 2.0

    override var acceptsFirstResponder: Bool { source != nil }
    override var isFlipped: Bool { true }

    private var editingUndo: UndoManager? { documentUndo ?? undoManager }

    // --- [LIFECYCLE]

    init() {
        let surfaceConfig = MetalSurfaceConfiguration(
            pixelFormat: .bgra8Unorm,
            colorSpace: .sRGB,
            wantsExtendedDynamicRangeContent: false,
            presentsWithTransaction: true,
        )
        weak var weakSelf: PencilCanvasHostView<ID>?
        self.metalSurface = MetalSurfaceView(
            scheduling: .onDemand { graph, drawable, _, _, _, _ throws(MetalPipelineError) in
                guard let host = weakSelf, let texture = host.backingTexture else { return }
                guard texture.width == drawable.texture.width, texture.height == drawable.texture.height else { return }
                graph.residency.retain(texture)
                graph.residency.retain(drawable.texture)
                try graph.computePass(label: "Graphics.PencilCanvas.Blit") { scope in
                    scope.copy(from: texture, to: drawable.texture)
                }
            },
            configuration: surfaceConfig,
        )
        super.init(frame: .zero)
        weakSelf = self
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureSubviews()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        bakeTask?.cancel()
        detachWindowObserver()
        previewPacer?.stop()
        metalSurface.tearDown()
    }

    private func configureSubviews() {
        addSubview(metalSurface)
        livePreviewLayer.isGeometryFlipped = true
        livePreviewLayer.contentsGravity = .topLeft
        layer?.addSublayer(livePreviewLayer)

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
        metalSurface.frame = bounds
        tabletInputView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        livePreviewLayer.frame = bounds
        CATransaction.commit()
        ensureBackingTexture(rebake: true)
    }

    func update(drawing: EditableField<ID, PKDrawing>, current: PKDrawing?, tool: PKInkingTool, environment: EnvironmentValues) {
        let isInputActive = environment.isEnabled && current != nil
        source = isInputActive ? drawing : nil
        tabletInputView.isInputEnabled = isInputActive
        self.tool = tool
        documentUndo = environment.undoManager
        renderActivity = environment.renderActivity
        let dark = environment.colorScheme == .dark
        let appearanceChanged = dark != isDarkAppearance
        isDarkAppearance = dark
        if source == nil || (contact != nil && (contact?.drawing.id != drawing.id || contact?.undoManager !== editingUndo)) {
            discardContact()
        }
        previewPacer?.updateActivity(renderActivity)
        let resolvedDrawing = current ?? PKDrawing()
        if resolvedDrawing != committed || appearanceChanged {
            synchronize(resolvedDrawing)
        }
    }

    func detach() {
        bakeTask?.cancel()
        bakeTask = nil
        discardContact()
        detachWindowObserver()
        tabletInputView.cancelActiveStroke()
        tabletInputView.onSample = nil
        tabletInputView.onProximity = nil
        metalSurface.tearDown()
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
                case .changedBackingProperties, .changedScreen:
                    self?.applyBackingScale(state.backingScaleFactor)
                case .willClose, .miniaturized, .applicationDeactivated:
                    self?.discardContact()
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
        applyBackingScale(unsafe window?.backingScaleFactor ?? 2.0)
    }

    private func applyBackingScale(_ scale: CGFloat) {
        guard scale.isFinite, scale > 0 else { return }
        backingScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        livePreviewLayer.contentsScale = scale
        CATransaction.commit()
        ensureBackingTexture(rebake: true)
    }

    // --- [TABLET_INPUT]

    private func handleTabletSample(phase: TabletSample.Phase, sample: TabletSample?) {
        switch (phase, sample) {
            case (.began, let sample?): beginStroke(with: sample)
            case (.changed, let sample?): appendSample(sample)
            case (.ended, let sample): finishStroke(at: sample)
            case (.cancelled, _): discardContact()
            case (.began, nil), (.changed, nil): break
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
        if drawing != committed { synchronize(drawing) }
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
        discardContact()
        let before = active.original
        let drawing = active.drawing
        guard active.undoManager === editingUndo, let source, let visible = source.value else { return }
        guard source.id == drawing.id, visible == before else {
            synchronize(visible)
            return
        }
        if let terminal { _ = active.append(terminal) }
        let undo = active.undoManager
        guard let stroke = active.finish() else { return }
        let after = before.appending(PKDrawing(strokes: CollectionOfOne(stroke)))
        Self.replaceDrawing(after, replacing: before, in: drawing, undo: undo)
        guard let latest = self.source, let displayed = latest.value else { return }
        if latest.id == drawing.id, displayed == after, committed == before {
            committed = after
            scheduleDirtyBake(drawing: after, dirtyRect: stroke.renderBounds.insetBy(dx: -4, dy: -4))
        } else {
            synchronize(displayed)
        }
    }

    private func discardContact() {
        contact = nil
        previewPacer?.stop()
        previewPacer = nil
        clearLivePreview()
    }

    // --- [METAL_BACKING_AND_LIVE_PREVIEW]

    private func schedulePreview() {
        guard !renderActivity.isPaused else {
            renderLivePreview(contact?.preview)
            return
        }
        if let previewPacer, previewPacer.isAttached {
            previewPacer.updateActivity(renderActivity)
            previewPacer.isPaused = false
        } else {
            let preferredRange: CAFrameRateRange =
                switch renderActivity {
                    case .throttled(let hz):
                        CAFrameRateRange(minimum: Float(max(1, min(hz, 60))), maximum: Float(max(1, hz)), preferred: Float(max(1, hz)))
                    case .active, .paused:
                        CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
                }
            let pacer = FramePacer(activity: renderActivity, preferredFrameRateRange: preferredRange) { [weak self] _ in
                self?.refreshPreview()
            }
            previewPacer = pacer
            pacer.attach(to: self)
        }
    }

    private func refreshPreview() {
        previewPacer?.isPaused = true
        renderLivePreview(contact?.preview)
    }

    private func clearLivePreview() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        livePreviewLayer.contents = nil
        livePreviewLayer.isHidden = true
        CATransaction.commit()
    }

    private func renderLivePreview(_ stroke: PKStroke?) {
        guard let stroke, bounds.width > 0, bounds.height > 0 else {
            clearLivePreview()
            return
        }
        let pixelWidth = max(1, Int((bounds.width * backingScale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * backingScale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let cgContext = unsafe CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
            )
        else { return }
        cgContext.scaleBy(x: backingScale, y: backingScale)
        cgContext.concatenate(stroke.transform)
        cgContext.setLineCap(.round)
        cgContext.setLineJoin(.round)
        let baseColor = stroke.ink.color.cgColor
        let points = Array(stroke.path)
        if points.count == 1, let dot = points.first {
            let radius = max(0.5, dot.size.width * 0.5)
            cgContext.setFillColor(baseColor.copy(alpha: min(1, max(0, dot.opacity))) ?? baseColor)
            cgContext.fillEllipse(in: CGRect(x: dot.location.x - radius, y: dot.location.y - radius, width: radius * 2, height: radius * 2))
        } else {
            for (start, end) in points.adjacentPairs() {
                let width = max(0.5, (start.size.width + end.size.width) * 0.5)
                let opacity = min(1, max(0, (start.opacity + end.opacity) * 0.5))
                cgContext.setStrokeColor(baseColor.copy(alpha: opacity) ?? baseColor)
                cgContext.setLineWidth(width)
                cgContext.beginPath()
                cgContext.move(to: start.location)
                cgContext.addLine(to: end.location)
                cgContext.strokePath()
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        livePreviewLayer.contents = cgContext.makeImage()
        livePreviewLayer.isHidden = false
        CATransaction.commit()
    }

    private func ensureBackingTexture(rebake: Bool) {
        let pixelWidth = max(1, Int((bounds.width * backingScale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * backingScale).rounded()))
        guard bounds.width > 0, bounds.height > 0, let device = metalSurface.metalLayer?.device ?? MTLCreateSystemDefaultDevice() else { return }
        if let existing = backingTexture, existing.width == pixelWidth, existing.height == pixelHeight {
            if rebake { scheduleFullBake(drawing: committed) }
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false,
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        backingTexture = device.makeTexture(descriptor: descriptor)
        scheduleFullBake(drawing: committed)
    }

    private func synchronize(_ edited: PKDrawing) {
        discardContact()
        committed = edited
        scheduleFullBake(drawing: edited)
    }

    private func scheduleFullBake(drawing: PKDrawing) {
        guard !bounds.isEmpty else { return }
        scheduleDirtyBake(drawing: drawing, dirtyRect: bounds)
    }

    private func scheduleDirtyBake(drawing: PKDrawing, dirtyRect: CGRect) {
        guard let texture = backingTexture, bounds.width > 0, bounds.height > 0 else { return }
        let clipped = dirtyRect.intersection(bounds)
        guard !clipped.isEmpty else { return }
        let scale = backingScale
        let originX = max(0, Int(floor(clipped.minX * scale)))
        let originY = max(0, Int(floor(clipped.minY * scale)))
        let maxX = min(texture.width, Int(ceil(clipped.maxX * scale)))
        let maxY = min(texture.height, Int(ceil(clipped.maxY * scale)))
        let regionWidth = maxX - originX
        let regionHeight = maxY - originY
        guard regionWidth > 0, regionHeight > 0 else { return }

        let sourceRect = CGRect(
            x: CGFloat(originX) / scale,
            y: CGFloat(originY) / scale,
            width: CGFloat(regionWidth) / scale,
            height: CGFloat(regionHeight) / scale,
        )
        let dark = isDarkAppearance
        bakeGeneration &+= 1
        let targetGeneration = bakeGeneration
        bakeTask?.cancel()
        bakeTask = Task { @MainActor [weak self] in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                let cgContext = unsafe CGContext(
                    data: nil,
                    width: regionWidth,
                    height: regionHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
                )
            else { return }
            let frame = CGRect(x: 0, y: 0, width: regionWidth, height: regionHeight)
            await drawing.draw(in: cgContext, frame: frame, from: sourceRect, darkUserInterfaceStyle: dark)
            guard !Task.isCancelled, let self, bakeGeneration == targetGeneration, backingTexture === texture,
                let base = unsafe cgContext.data
            else { return }
            unsafe texture.replace(
                region: MTLRegionMake2D(originX, originY, regionWidth, regionHeight),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: cgContext.bytesPerRow,
            )
            metalSurface.requestRedraw()
        }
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
