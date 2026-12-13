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

    private static let tilePixels = 512
    private static let tilesPerEdge = 4096 / tilePixels
    private static let tileBudget = tilesPerEdge * tilesPerEdge / 4

    let scale: CGFloat
    let isDark: Bool

    init?(viewport: CGSize, backingScale: CGFloat, isDark: Bool) {
        switch viewport {
        case let size where size.isFinite && size.width > 0 && size.height > 0 && backingScale.isFinite && backingScale > 0:
            let capacity =
                (2...Self.tilesPerEdge).map { columns in
                    let rows = min(Self.tilesPerEdge, Self.tileBudget / columns)
                    return min(CGFloat((columns - 1) * Self.tilePixels) / size.width, CGFloat((rows - 1) * Self.tilePixels) / size.height)
                }.max() ?? 0
            let scale = min(backingScale, capacity.nextDown)
            switch scale {
            case let scale where scale > 0 && (CGFloat(Self.tilePixels) / scale).isFinite:
                self.scale = scale
                self.isDark = isDark
            default: return nil
            }
        default: return nil
        }
    }

    private var tileLength: CGFloat { CGFloat(Self.tilePixels) / scale }

    func tiles(in area: CGRect) -> Set<SIMD2<Int>> {
        let length = tileLength
        return
            switch (
                Int(exactly: (area.minX / length).rounded(.down)), Int(exactly: (area.minY / length).rounded(.down)), Int(exactly: (area.maxX / length).rounded(.up)),
                Int(exactly: (area.maxY / length).rounded(.up))
            )
        {
        case let (left?, top?, right?, bottom?) where !area.isEmpty && left < right && top < bottom:
            {
                let columns = right.subtractingReportingOverflow(left)
                let rows = bottom.subtractingReportingOverflow(top)
                return !columns.overflow && !rows.overflow && columns.partialValue <= Self.tilesPerEdge && rows.partialValue <= Self.tilesPerEdge
                    ? Set(product(left..<right, top..<bottom).prefix(Self.tileBudget).map { column, row in SIMD2(column, row) }) : []
            }()
        default: []
        }
    }

    func frame(of tile: SIMD2<Int>) -> CGRect {
        let length = tileLength
        return CGRect(x: CGFloat(tile.x) * length, y: CGFloat(tile.y) * length, width: length, height: length)
    }

    @concurrent func render(_ drawing: PKDrawing, tiles: Set<SIMD2<Int>>, damage: CGRect, preview: (tool: DrawingTool, stroke: PKStroke)?) async -> Patch? {
        let edit = preview.map { $0.tool.applying($0.stroke, to: drawing) }
        let drawing = edit?.drawing ?? drawing
        let damage = damage.union(edit?.damage ?? .null)
        let keys = edit == nil ? tiles : tiles.filter { damage.intersects(frame(of: $0)) }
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
        let edge = Self.tilePixels
        switch CGColorSpace(name: CGColorSpace.sRGB) {
        case let colorSpace?:
            let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            switch unsafe CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: format) {
            case let context?:
                await drawing.draw(in: context, frame: CGRect(x: 0, y: 0, width: edge, height: edge), from: region, darkUserInterfaceStyle: isDark)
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
        let accepted: CGImage?
    }

    private struct Draft {
        let id: UUID
        let damage: CGRect
    }

    private let tablet = TabletInputView()
    private let drawingLayer = CALayer()
    private lazy var pacer = FramePacer(isPaused: true) { [weak self] _ in self?.drawFrame() }

    private var raster: InkRaster?
    private var visibleTiles: Set<SIMD2<Int>> = []
    private var mountedRaster: InkRaster?
    private var tiles: [SIMD2<Int>: Tile] = [:]
    private var replacement: [SIMD2<Int>: CGImage?] = [:]
    private var rasterTask: Task<Void, Never>?
    private var committedDamage = CGRect.null
    private var shownDraft: Draft?
    private var newSample = false
    private var revision: UInt64 = 0

    private var source: PencilCanvas<ID>?
    private weak var documentUndo: UndoManager?
    private weak var observedClip: NSClipView?
    private var clippingObservations: [NotificationCenter.ObservationToken] = []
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
        clippingObservations.forEach(NotificationCenter.default.removeObserver)
    }

    override func layout() {
        super.layout()
        tablet.frame = bounds
        withoutLayerActions { drawingLayer.frame = bounds }
        observeClip(enclosingScrollView?.contentView)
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
        let incoming = committing ? nil : current ?? PKDrawing()
        incoming.map(synchronize)
        updateRaster()
        scheduleFrame()
    }

    func detach() {
        cancelContact()
        rasterTask?.cancel()
        renderActivity = .paused
        pacer.stop()
        observeClip(nil)
        tablet.cancelActiveStroke()
        tablet.onSample = nil
        source = nil
        documentUndo = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch newWindow {
        case let replacement where unsafe window !== replacement:
            observeClip(nil)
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
        observeClip(enclosingScrollView?.contentView)
        updateRaster()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeClip(enclosingScrollView?.contentView)
        updateRaster()
    }

    private func observeClip(_ clip: NSClipView?) {
        switch (clip, observedClip) {
        case let (clip?, current?) where clip === current: break
        default:
            clippingObservations.forEach(NotificationCenter.default.removeObserver)
            observedClip = clip
            clippingObservations =
                clip.map { clip in
                    clip.postsBoundsChangedNotifications = true
                    clip.postsFrameChangedNotifications = true
                    let center = NotificationCenter.default
                    return [
                        center.addObserver(of: clip, for: NSView.BoundsDidChangeMessage.self) { [weak self] _ in self?.updateRaster() },
                        center.addObserver(of: clip, for: NSView.FrameDidChangeMessage.self) { [weak self] _ in self?.updateRaster() }
                    ]
                } ?? []
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        (resigned ? tablet : nil)?.cancelActiveStroke()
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
                            replacement.removeAll(keepingCapacity: true)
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
        switch (shownDraft, mountedRaster) {
        case let (draft?, raster?) where draft.id == id:
            withoutLayerActions { tiles.lazy.filter { key, _ in draft.damage.intersects(raster.frame(of: key)) }.forEach { _, tile in tile.layer.contents = tile.accepted } }
            shownDraft = nil
        default: break
        }
    }

    // --- [RASTER]

    private func updateRaster() {
        let visible = bounds.intersection(visibleRect)
        let next: InkRaster? =
            switch unsafe window {
            case .some:
                {
                    let viewport = observedClip.map { convert($0.bounds.size, from: $0) } ?? visible.size
                    let density = convertToBacking(CGSize(width: 1, height: 1))
                    return InkRaster(viewport: viewport, backingScale: max(density.width, density.height), isDark: isDark)
                }()
            case nil: nil
            }
        let keys = next?.tiles(in: visible) ?? []
        switch (next == raster, keys == visibleTiles) {
        case (true, true): break
        default:
            switch next {
            case raster: replacement = replacement.filter { keys.contains($0.key) }
            default:
                revision &+= 1
                rasterTask?.cancel()
                replacement.removeAll(keepingCapacity: true)
            }
            raster = next
            visibleTiles = keys
            switch next {
            case mountedRaster:
                let leaving = Set(tiles.keys).subtracting(keys)
                withoutLayerActions { leaving.forEach { tiles.removeValue(forKey: $0)?.layer.removeFromSuperlayer() } }
            case nil:
                withoutLayerActions { tiles.values.forEach { $0.layer.removeFromSuperlayer() } }
                tiles.removeAll(keepingCapacity: true)
                mountedRaster = nil
                shownDraft = nil
            case let replacementRaster?: withoutLayerActions { mountReplacement(from: replacementRaster) }
            }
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
            replacement.removeAll(keepingCapacity: true)
            scheduleFrame()
        }
    }

    private func scheduleFrame() {
        let hasPending = !committedDamage.isNull || newSample || raster != mountedRaster || !visibleTiles.isSubset(of: tiles.keys)
        pacer.isPaused = rasterTask != nil || visibleTiles.isEmpty || !hasPending
    }

    private func drawFrame() {
        pacer.isPaused = true
        switch (!renderActivity.isPaused && rasterTask == nil, raster) {
        case (true, let raster?) where !visibleTiles.isEmpty:
            let damage = committedDamage
            let keys = raster == mountedRaster ? visibleTiles.filter { tiles[$0] == nil || damage.intersects(raster.frame(of: $0)) } : visibleTiles.subtracting(replacement.keys)
            switch (keys.isEmpty, newSample) {
            case (false, _): render(in: raster, tiles: keys, draft: nil, damage: .null)
            case (true, let hasSample):
                shownDraft = damage.isNull ? shownDraft : nil
                committedDamage = .null
                newSample = false
                switch (hasSample, contact?.id, contact?.preview, contact?.tool) {
                case (true, let id?, let stroke?, let tool?): render(in: raster, tiles: visibleTiles, draft: (id, tool, stroke), damage: shownDraft?.damage ?? .null)
                default: break
                }
            }
        default: break
        }
    }

    private func render(in raster: InkRaster, tiles: Set<SIMD2<Int>>, draft: (id: UUID, tool: DrawingTool, stroke: PKStroke)?, damage: CGRect) {
        let revision = revision
        let drawing = committed
        rasterTask = Task { @MainActor [weak self] in
            let rendered = await raster.render(drawing, tiles: tiles, damage: damage, preview: draft.map { ($0.tool, $0.stroke) })
            switch self {
            case let owner?:
                owner.rasterTask = nil
                switch (rendered, Task.isCancelled || owner.renderActivity.isPaused, owner.revision == revision) {
                case (let patch?, false, true) where draft?.id == owner.contact?.id || draft == nil: owner.install(patch, from: raster, draft: draft?.id)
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

    private func install(_ patch: InkRaster.Patch, from raster: InkRaster, draft: UUID?) {
        let images = patch.images.filter { visibleTiles.contains($0.key) }
        withoutLayerActions {
            switch (raster == mountedRaster, draft) {
            case (true, let id?):
                images.forEach { key, image in tiles[key]?.layer.contents = image }
                shownDraft = Draft(id: id, damage: patch.damage)
            case (true, nil):
                mount(images, from: raster)
                shownDraft = committedDamage.isNull ? shownDraft : nil
                committedDamage = .null
            case (false, nil):
                images.forEach { key, image in _ = replacement.updateValue(image, forKey: key) }
                mountReplacement(from: raster)
            case (false, .some): break
            }
        }
    }

    private func mountReplacement(from raster: InkRaster) {
        switch visibleTiles.first {
        case .some where visibleTiles.isSubset(of: replacement.keys):
            tiles.values.forEach { $0.layer.removeFromSuperlayer() }
            tiles.removeAll(keepingCapacity: true)
            mount(replacement.map { ($0.key, $0.value) }, from: raster)
            mountedRaster = raster
            replacement.removeAll(keepingCapacity: true)
            shownDraft = nil
            committedDamage = .null
            newSample = contact != nil
        default: break
        }
    }

    private func mount(_ images: [(key: SIMD2<Int>, image: CGImage?)], from raster: InkRaster) {
        images.forEach { key, image in
            let layer: CALayer
            switch tiles[key] {
            case let existing?: layer = existing.layer
            case nil:
                layer = CALayer()
                layer.frame = raster.frame(of: key)
                layer.contentsScale = raster.scale
                drawingLayer.addSublayer(layer)
            }
            layer.contents = image
            tiles[key] = Tile(layer: layer, accepted: image)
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
