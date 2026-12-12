internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import Desktop
public import Foundation
public import Interface
public import PencilKit
internal import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private enum DrawingTool: Sendable {
    case ink(PKInkingTool)
    case erase(PKEraserTool)

    struct Profile {
        let ink: PKInk
        let widths: ClosedRange<CGFloat>
        let azimuth: CGFloat

        @MainActor func point(from sample: TabletSample, startedAt: TimeInterval, pressure: (@MainActor (TabletSample) -> CGFloat)?) -> ValidatedStrokePoint? {
            let force =
                switch sample.source {
                case .primaryMouse: CGFloat(1)
                case .tablet, .forceTouch: pressure?(sample) ?? sample.pressure
                }
            let normalized = force.isFinite ? min(max(force, 0), 1) : sample.pressure
            let diameter = widths.lowerBound.addingProduct(widths.upperBound - widths.lowerBound, normalized)
            let angle = ((sample.azimuth ?? azimuth) + sample.rotation * .pi / 180).truncatingRemainder(dividingBy: 2 * .pi)
            return FinitePoint(sample.location).flatMap { location in
                ValidatedStrokePoint(
                    location: location, timeOffset: sample.timestamp - startedAt, size: CGSize(width: diameter, height: diameter), force: UnitInterval(rawValue: normalized) ?? .one,
                    azimuth: angle < 0 ? angle + 2 * .pi : angle, altitude: sample.altitude)
            }
        }
    }

    init?(_ tool: any PKTool) {
        switch tool {
        case let ink as PKInkingTool: self = .ink(ink)
        case let eraser as PKEraserTool: self = .erase(eraser)
        default: return nil
        }
    }

    var profile: Profile? {
        switch self {
        case .ink(let tool) where tool.inkType.validWidthRange.contains(tool.width) && tool.azimuth.isFinite:
            return Profile(ink: tool.ink, widths: tool.inkType.validWidthRange.lowerBound...tool.width, azimuth: tool.azimuth)
        case .erase(let tool):
            let nativeWidth = PKEraserTool.EraserType.fixedWidthBitmap
            let width = nativeWidth.validWidthRange.contains(tool.width) ? tool.width : nativeWidth.defaultWidth
            let lower = tool.eraserType == .bitmap ? min(width, PKInkingTool.InkType.monoline.validWidthRange.lowerBound) : width
            return Profile(ink: PKInk(.monoline), widths: lower...width, azimuth: 0)
        case .ink: return nil
        }
    }

    func applying(_ stroke: PKStroke, to original: PKDrawing) -> (drawing: PKDrawing, damage: CGRect) {
        let area = stroke.renderBounds.insetBy(dx: -4, dy: -4)
        switch self {
        case .ink: return (original.appending(PKDrawing(strokes: CollectionOfOne(stroke))), area)
        case .erase(let eraser):
            switch eraser.eraserType {
            case .vector:
                let (kept, removed) = original.strokes.partitioned { candidate in
                    switch candidate.renderBounds.intersection(area) {
                    case .null: return false
                    default:
                        let single = PKDrawing(strokes: CollectionOfOne(candidate))
                        return single.erasingPath(stroke.path) != single
                    }
                }
                let damage = removed.reduce(CGRect.null) { area, stroke in area.union(stroke.renderBounds.insetBy(dx: -4, dy: -4)) }
                return (removed.isEmpty ? original : PKDrawing(strokes: kept), damage)
            case .bitmap, .fixedWidthBitmap: return (original.erasingPath(stroke.path), area)
            @unknown default: return (original, .null)
            }
        }
    }
}

@MainActor private struct DrawingContact<ID: Hashable>: ~Copyable {
    let source: TabletPointerSource
    let fieldID: ID
    let original: PKDrawing
    let undoManager: UndoManager?
    let tool: DrawingTool
    private let startedAt: TimeInterval
    private let profile: DrawingTool.Profile
    private let pressure: (@MainActor (TabletSample) -> CGFloat)?
    private var stroke: InProgressInkStroke

    var id: UUID { stroke.id }

    init?(fieldID: ID, original: PKDrawing, undoManager: UndoManager?, tool: DrawingTool, first: TabletSample, creationDate: Date, pressure: (@MainActor (TabletSample) -> CGFloat)?) {
        let origin = tool.profile.flatMap { profile in profile.point(from: first, startedAt: first.timestamp, pressure: pressure).map { (profile, $0) } }
        switch origin {
        case let (profile, point)?:
            switch InProgressInkStroke(ink: profile.ink, creationDate: creationDate, startingWith: point) {
            case let stroke?:
                source = first.source
                self.fieldID = fieldID
                self.original = original
                self.undoManager = undoManager
                self.tool = tool
                startedAt = first.timestamp
                self.profile = profile
                self.pressure = pressure
                self.stroke = stroke
            case nil: return nil
            }
        case nil: return nil
        }
    }

    @discardableResult mutating func append(_ sample: TabletSample) -> Bool {
        let owns = sample.source == source || source == .primaryMouse && sample.source == .forceTouch
        return switch owns ? profile.point(from: sample, startedAt: startedAt, pressure: pressure) : nil {
        case let point?: stroke.append(point)
        case nil: false
        }
    }

    var preview: PKStroke? { stroke.preview }

    consuming func finish() -> PKStroke? { stroke.finish() }
}

private struct InkRaster: Equatable, Sendable {
    struct Patch: Sendable {
        let damage: CGRect
        let images: [(key: SIMD2<Int>, image: CGImage?)]
    }

    static let tilePixels = 512
    private static let maxEdge = 4096.0
    private static let maxPixels = maxEdge * maxEdge / 4

    let bounds: CGRect
    let scale: CGFloat
    let isDark: Bool

    init?(bounds: CGRect, backingScale: CGFloat, isDark: Bool) {
        let width = bounds.width
        let height = bounds.height
        let longest = max(width, height)
        let scale = min(backingScale, Self.maxEdge / longest, (Self.maxPixels / (width * height)).squareRoot())
        switch scale {
        case let scale where !bounds.isEmpty && bounds.origin.isFinite && bounds.size.isFinite && scale.isFinite && scale > 0:
            self.bounds = CGRect(origin: bounds.origin, size: CGSize(width: (width * scale).rounded(.up) / scale, height: (height * scale).rounded(.up) / scale))
            self.scale = scale
            self.isDark = isDark
        default: return nil
        }
    }

    private var tileLength: CGFloat { CGFloat(Self.tilePixels) / scale }

    func tiles(in damage: CGRect) -> [SIMD2<Int>] {
        let area = damage.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let length = tileLength
        return
            switch (
                Int(exactly: (area.minX / length).rounded(.down)), Int(exactly: (area.minY / length).rounded(.down)), Int(exactly: (area.maxX / length).rounded(.up)),
                Int(exactly: (area.maxY / length).rounded(.up))
            )
        {
        case let (left?, top?, right?, bottom?) where left < right && top < bottom: (top..<bottom).flatMap { row in (left..<right).map { column in SIMD2(column, row) } }
        default: []
        }
    }

    func frame(of tile: SIMD2<Int>) -> CGRect {
        let length = tileLength
        return CGRect(x: bounds.minX + CGFloat(tile.x) * length, y: bounds.minY + CGFloat(tile.y) * length, width: length, height: length).intersection(bounds)
    }

    @concurrent func render(_ drawing: PKDrawing, damage: CGRect, preview: (tool: DrawingTool, stroke: PKStroke)?) async -> Patch? {
        let edit = preview.map { $0.tool.applying($0.stroke, to: drawing) }
        let drawing = edit?.drawing ?? drawing
        let damage = damage.union(edit?.damage ?? .null)
        let keys = tiles(in: damage)
        let drawingBounds = drawing.bounds
        let drawn = await withTaskGroup(of: (key: SIMD2<Int>, image: CGImage?)?.self) { group in
            keys.forEach { key in
                _ = group.addTaskUnlessCancelled {
                    let region = frame(of: key)
                    switch drawingBounds.intersection(region) {
                    case .null: return (key, nil)
                    default: return await image(for: drawing, in: region).map { (key, $0) }
                    }
                }
            }
            return await group.reduce(into: [(key: SIMD2<Int>, image: CGImage?)]()) { results, tile in
                switch tile {
                case let tile?: results.append(tile)
                case nil: break
                }
            }
        }
        return Task.isCancelled || drawn.count != keys.count ? nil : Patch(damage: damage, images: drawn)
    }

    private func image(for drawing: PKDrawing, in region: CGRect) async -> CGImage? {
        let width = Int(exactly: (region.width * scale).rounded())
        let height = Int(exactly: (region.height * scale).rounded())
        switch (width, height, CGColorSpace(name: CGColorSpace.sRGB)) {
        case (let width?, let height?, let colorSpace?) where width > 0 && height > 0:
            let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            switch unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: format) {
            case let context?:
                await drawing.draw(in: context, frame: CGRect(x: 0, y: 0, width: width, height: height), from: region, darkUserInterfaceStyle: isDark)
                return context.makeImage()
            case nil: return nil
            }
        default: return nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class PencilCanvasHostView<ID: Hashable>: NSView {
    // --- [STATE]

    private struct Tile {
        let layer: CALayer
        var accepted: CGImage?
    }

    private struct Draft {
        let id: UUID
        let damage: CGRect
    }

    private let tablet = TabletInputView()
    private let drawingLayer = CALayer()
    private lazy var pacer = FramePacer(isPaused: true) { [weak self] _ in self?.drawFrame() }

    private var raster: InkRaster?
    private var tiles: [SIMD2<Int>: Tile] = [:]
    private var rasterTask: Task<Void, Never>?
    private var committedDamage = CGRect.null
    private var shownDraft: Draft?
    private var newSample = false
    private var revision: UInt64 = 0

    private var source: PencilCanvas<ID>?
    private weak var documentUndo: UndoManager?
    private var clippingObservation: NotificationCenter.ObservationToken?
    private var committed = PKDrawing()
    private var contact: DrawingContact<ID>?
    private var committing = false
    private var renderActivity: RenderActivity = .active
    private var isDark = false

    override var acceptsFirstResponder: Bool { source != nil }
    override var isFlipped: Bool { true }

    private var editingUndo: UndoManager? { documentUndo ?? undoManager }

    // --- [LIFECYCLE]

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        drawingLayer.isGeometryFlipped = true
        drawingLayer.masksToBounds = true
        layer?.addSublayer(drawingLayer)
        tablet.isTransparentToHitTesting = false
        addSubview(tablet)
        tablet.onSample = { [weak self] phase, sample in self?.handle(phase, sample: sample) }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { nil }

    isolated deinit {
        rasterTask?.cancel()
        clippingObservation.take().map(NotificationCenter.default.removeObserver)
    }

    override func layout() {
        super.layout()
        tablet.frame = bounds
        withoutLayerActions { drawingLayer.frame = bounds }
        updateRaster()
    }

    func update(_ configuration: PencilCanvas<ID>, current: PKDrawing?, environment: EnvironmentValues) {
        source = environment.isEnabled && current != nil ? configuration : nil
        tablet.isInputEnabled = source != nil
        documentUndo = environment.undoManager
        renderActivity = environment.renderActivity
        pacer.updateActivity(renderActivity)
        switch renderActivity {
        case .paused: rasterTask?.cancel()
        default: break
        }
        isDark = environment.colorScheme == .dark
        switch contact {
        case let active? where source == nil || active.fieldID != configuration.drawing.id || active.undoManager !== editingUndo || active.original != current: tablet.cancelActiveStroke()
        default: break
        }
        if !committing { synchronize(current ?? PKDrawing()) }
        updateRaster()
        scheduleFrame()
    }

    func detach() {
        cancelContact()
        rasterTask?.cancel()
        renderActivity = .paused
        pacer.stop()
        clippingObservation.take().map(NotificationCenter.default.removeObserver)
        tablet.cancelActiveStroke()
        tablet.onSample = nil
        source = nil
        documentUndo = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch newWindow {
        case let replacement where unsafe window !== replacement:
            clippingObservation.take().map(NotificationCenter.default.removeObserver)
            pacer.stop()
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch unsafe window {
        case .some: pacer.attach(to: self)
        case nil: break
        }
        clippingObservation.take().map(NotificationCenter.default.removeObserver)
        clippingObservation = enclosingScrollView.map { scroll in
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(of: clip, for: NSView.BoundsDidChangeMessage.self) { [weak self] _ in self?.updateRaster() }
        }
        updateRaster()
        scheduleFrame()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { tablet.cancelActiveStroke() }
        return resigned
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateRaster()
    }

    override func cancelOperation(_ sender: Any?) {
        switch contact {
        case .some: tablet.cancelActiveStroke()
        case nil: super.cancelOperation(sender)
        }
    }

    // --- [INPUT]

    private func handle(_ phase: TabletSample.Phase, sample: TabletSample?) {
        switch (phase, sample) {
        case (.began, let sample?):
            switch (unsafe window, source, source?.drawing.value) {
            case let (window?, configuration?, original?) where visibleRect.contains(sample.location) && window.makeFirstResponder(self):
                cancelContact()
                synchronize(original)
                switch configuration.toolForContact(sample).flatMap(DrawingTool.init) {
                case let tool?:
                    contact = DrawingContact(
                        fieldID: configuration.drawing.id, original: original, undoManager: editingUndo, tool: tool, first: sample, creationDate: .now, pressure: configuration.mapPressure)
                case nil: break
                }
                newSample = contact != nil
                scheduleFrame()
            default: break
            }
        case (.changed, let sample?) where contact?.append(sample) == true:
            newSample = true
            scheduleFrame()
        case (.ended, let sample): finishContact(at: sample)
        case (.cancelled, _): cancelContact()
        case (.began, nil), (.changed, _): break
        }
    }

    private func finishContact(at terminal: TabletSample?) {
        newSample = false
        committing = true
        defer { committing = false }
        switch contact.take() {
        case var active?:
            let id = active.id
            let tool = active.tool
            switch (source?.drawing, source?.drawing.value) {
            case let (field?, current?) where field.id == active.fieldID && active.undoManager === editingUndo && current == active.original:
                terminal.map { _ = active.append($0) }
                switch active.finish() {
                case let stroke?:
                    let edit = tool.applying(stroke, to: current)
                    switch edit.drawing {
                    case current: restoreDraft(id)
                    default:
                        Self.replaceDrawing(edit.drawing, replacing: current, in: field, undo: editingUndo)
                        switch source?.drawing.value {
                        case let value? where value == edit.drawing && committed == current:
                            committed = value
                            revision &+= 1
                            committedDamage = committedDamage.union(edit.damage).union(shownDraft?.damage ?? .null)
                        default:
                            restoreDraft(id)
                            synchronize(source?.drawing.value ?? PKDrawing())
                        }
                    }
                case nil: restoreDraft(id)
                }
            default:
                restoreDraft(id)
                synchronize(source?.drawing.value ?? PKDrawing())
            }
        case nil: break
        }
        scheduleFrame()
    }

    private func cancelContact() {
        let id = contact?.id
        contact = nil
        newSample = false
        id.map(restoreDraft)
    }

    private func restoreDraft(_ id: UUID) {
        switch (shownDraft, raster) {
        case let (draft?, raster?) where draft.id == id:
            withoutLayerActions { raster.tiles(in: draft.damage).forEach { key in tiles[key]?.layer.contents = tiles[key]?.accepted } }
            shownDraft = nil
        default: break
        }
    }

    // --- [RASTER]

    private func updateRaster() {
        let next = InkRaster(bounds: bounds.intersection(visibleRect), backingScale: unsafe window?.backingScaleFactor ?? 1, isDark: isDark)
        switch raster {
        case next: break
        default:
            revision &+= 1
            raster = next
            withoutLayerActions { tiles.values.forEach { $0.layer.removeFromSuperlayer() } }
            tiles.removeAll(keepingCapacity: true)
            shownDraft = nil
            committedDamage = committed.bounds
            newSample = contact != nil
            scheduleFrame()
        }
    }

    private func synchronize(_ drawing: PKDrawing) {
        switch drawing {
        case committed: break
        default:
            cancelContact()
            shownDraft.map { restoreDraft($0.id) }
            committedDamage = committedDamage.union(committed.bounds).union(drawing.bounds).insetBy(dx: -4, dy: -4)
            committed = drawing
            revision &+= 1
            scheduleFrame()
        }
    }

    private func scheduleFrame() { pacer.isPaused = rasterTask != nil || raster == nil || (committedDamage.isNull && !newSample) }

    private func drawFrame() {
        pacer.isPaused = true
        switch (!renderActivity.isPaused && rasterTask == nil, raster, committedDamage.isNull) {
        case (true, let raster?, false): render(in: raster, draft: nil, damage: committedDamage)
        case (true, let raster?, true) where newSample:
            newSample = false
            switch (contact?.id, contact?.preview, contact?.tool) {
            case let (id?, stroke?, tool?): render(in: raster, draft: (id, tool, stroke), damage: shownDraft?.damage ?? .null)
            default: break
            }
        default: break
        }
    }

    private func render(in raster: InkRaster, draft: (id: UUID, tool: DrawingTool, stroke: PKStroke)?, damage: CGRect) {
        let revision = revision
        let drawing = committed
        rasterTask = Task { @MainActor [weak self] in
            let rendered = await raster.render(drawing, damage: damage, preview: draft.map { ($0.tool, $0.stroke) })
            switch self {
            case let owner?:
                owner.rasterTask = nil
                switch (rendered, Task.isCancelled || owner.renderActivity.isPaused, owner.revision == revision) {
                case (let patch?, false, true) where draft?.id == owner.contact?.id || draft == nil: owner.install(patch.images, from: raster, draft: draft?.id, damage: patch.damage)
                case (_, _, true): owner.newSample = owner.contact != nil
                default: break
                }
                switch (rendered, Task.isCancelled || owner.revision != revision) {
                case (.some, _), (_, true): owner.scheduleFrame()
                default: break
                }
            case nil: break
            }
        }
    }

    private func install(_ images: [(key: SIMD2<Int>, image: CGImage?)], from raster: InkRaster, draft: UUID?, damage: CGRect) {
        withoutLayerActions {
            images.forEach { key, image in
                switch (tiles[key], image) {
                case (nil, nil): break
                case (let existing, let image):
                    let layer = existing?.layer ?? CALayer()
                    switch layer.superlayer {
                    case nil: drawingLayer.addSublayer(layer)
                    case .some: break
                    }
                    layer.frame = raster.frame(of: key)
                    layer.contentsScale = raster.scale
                    layer.contents = image
                    tiles[key] = Tile(layer: layer, accepted: draft == nil ? image : existing?.accepted)
                }
            }
        }
        shownDraft = draft.map { Draft(id: $0, damage: damage) }
        switch draft {
        case nil: committedDamage = .null
        case .some: break
        }
    }

    private func withoutLayerActions(_ update: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        update()
        CATransaction.commit()
    }

    // --- [HISTORY]

    private static func replaceDrawing(_ next: PKDrawing, replacing previous: PKDrawing, in drawing: EditableField<ID, PKDrawing>, undo: UndoManager?) {
        switch (drawing.commit(next, replacing: previous), undo) {
        case let (applied?, manager?) where applied != previous && drawing.value == applied:
            manager.registerUndo(withTarget: manager) { manager in Self.replaceDrawing(previous, replacing: applied, in: drawing, undo: manager) }
        default: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct PencilCanvas<ID: Hashable>: View {
    fileprivate let drawing: EditableField<ID, PKDrawing>
    fileprivate let mapPressure: (@MainActor (TabletSample) -> CGFloat)?
    fileprivate let toolForContact: @MainActor (TabletSample) -> (any PKTool)?
    private let label: LocalizedStringResource?

    public init(
        drawing: EditableField<ID, PKDrawing>, tool: PKInkingTool = .init(.pen), eraser: PKEraserTool = .init(.bitmap), toolForContact: (@MainActor (TabletSample) -> (any PKTool)?)? = nil,
        mapPressure: (@MainActor (TabletSample) -> CGFloat)? = nil, accessibilityLabel: LocalizedStringResource? = nil
    ) {
        self.drawing = drawing
        self.mapPressure = mapPressure
        self.toolForContact =
            toolForContact ?? { sample in
                switch sample.deviceType {
                case .eraser: eraser
                default: tool
                }
            }
        label = accessibilityLabel
    }

    public var body: some View { PencilCanvasSurface(configuration: self, current: drawing.value).id(drawing.id).accessibilityLabel(label.map(Text.init) ?? Text("Drawing", bundle: .module)) }
}

private struct PencilCanvasSurface<ID: Hashable>: NSViewRepresentable {
    let configuration: PencilCanvas<ID>
    let current: PKDrawing?

    func makeNSView(context _: Context) -> PencilCanvasHostView<ID> { PencilCanvasHostView<ID>(frame: .zero) }

    func updateNSView(_ view: PencilCanvasHostView<ID>, context: Context) { view.update(configuration, current: current, environment: context.environment) }

    static func dismantleNSView(_ view: PencilCanvasHostView<ID>, coordinator _: Void) { view.detach() }
}
