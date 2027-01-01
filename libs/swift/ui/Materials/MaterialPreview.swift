internal import Concurrency
internal import Effects
internal import Encoding
internal import Files
public import Foundation
internal import Imaging
public import ImagingLayout
internal import Interface
public import Materials
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var materialPreviewStyle = MaterialPreview.Style()
    @Entry public var materialPreviewAngles: [(name: LocalizedStringResource, view: material_view)] = [(.face, .face), (.grazing, .grazing), (.closeUp, .close), (.corner, .corner)]
}

public struct MaterialPreview: View {
    public enum Form: CaseIterable, Hashable, Sendable {
        case tile
        case sphere
        case cube

        public var title: LocalizedStringResource {
            switch self {
            case .tile: LocalizedStringResource("Tile", bundle: .module)
            case .sphere: LocalizedStringResource("Sphere", bundle: .module)
            case .cube: LocalizedStringResource("Cube", bundle: .module)
            }
        }
    }

    @MemberwiseInit(.public) public struct Stage: Equatable, Sendable {
        public var form: Form = .tile
        public var meters: Float? = nil
        public var framing: MaterialViewport.Framing = .views([.face])

        public init(form: Form = .tile, meters: Float? = nil, views: [material_view]) { self.init(form: form, meters: meters, framing: .views(views)) }

        public var views: [material_view] {
            get {
                switch framing {
                case .views(let views): views
                case .pose, .camera: []
                }
            }
            set { framing = .views(newValue) }
        }
    }

    @MemberwiseInit(.public) public struct Style: Equatable, Sendable {
        public var focus: imaging_lens_focus = imaging_lens_focus()
        public var quality: MaterialViewport.Quality = MaterialViewport.Quality()
        public var tileThickness: Float = 0.06
        public var relief: Float = 1
        public var cubeRounding: Float = 0
        public var cells: UInt32 = 0
        public var turn: Angle = .degrees(15)
        public var zoom: Double = 1.25
        public var orbit: Angle = .degrees(180)
    }

    private struct Lighting: Equatable, Sendable {
        let studio: Studio
        let revision: UInt64

        static func == (one: Self, other: Self) -> Bool { one.studio === other.studio && one.revision == other.revision }
    }

    private struct Scene: Equatable, Sendable {
        let subject: MaterialSubject
        let document: UUID?
        let stage: Stage
        let lighting: Lighting?
        let focus: imaging_lens_focus
        let thickness: Float
        let relief: Float
        let rounding: Float
        let cells: UInt32

        func keepsCamera(from previous: Self) -> Bool { stage == previous.stage && document == previous.document && (document != nil || subject == previous.subject) }

        func shape(using source: MaterialSubject) async throws(RenderingError) -> MaterialScene.Shape {
            let program = try await source.program
            let width = stage.meters ?? program.width
            try RenderingError.require(width > 0 && width.isFinite, .parameters)
            let surface = MaterialSurface.program(program, extent: SIMD2(repeating: width))
            let shape: MaterialScene.Shape =
                switch stage.form {
                case .tile: .init([surface], as: .plane, depth: relief, thickness: thickness * width)
                case .sphere: .init([surface], as: .sphere, cells: cells, size: SIMD2(repeating: .pi * width), depth: relief)
                case .cube: .init([surface], as: .cube, cells: cells, size: SIMD2(3, 2) * width, depth: relief, rounding: rounding)
                }
            try RenderingError.require(shape.size.x.isFinite && shape.size.y.isFinite && shape.thickness.isFinite && shape.thickness >= 0, .parameters)
            return shape
        }
    }

    private struct Request: Equatable, Sendable {
        let scene: Scene
        let size: SIMD2<Int>
        let pose: CameraPose?
        let quality: MaterialViewport.Quality
        let isIdentified: Bool
        let attempt: UInt
    }

    private struct Drawing {
        let id = UUID()
        let request: Request
        let source: MaterialSubject
        var candidate: MaterialViewport.Picture?
        var last: (id: UUID, picture: MaterialViewport.Picture)?
        var isPresented = false
        var tap: (id: UUID, pixel: SIMD2<Int>)?
        var failure: RenderingError?

        var content: (id: UUID, picture: MaterialViewport.Picture)? { candidate.map { (id, $0) } ?? last }
        var presented: MaterialViewport.Picture? { isPresented ? last?.picture : nil }
        var acknowledged: MaterialViewport.Picture? { last?.id == id ? presented : nil }
    }

    private struct Move {
        let anchor: CameraPose
        let radiansPerPoint: Double
        var travel: CGSize = .zero
        var zoom: Double = 1
        var isDragging = false
        var isZooming = false

        var pose: CameraPose? {
            let angles = SIMD2(Double(travel.width), Double(travel.height)) * radiansPerPoint
            let factor = 1 / zoom
            return angles.x.isFinite && angles.y.isFinite && factor > 0 && factor.isFinite ? anchor.orbited(by: angles, vertical: anchor.up).dollied(by: factor) : nil
        }
    }

    @Environment(Studio.self) private var studio: Studio?
    @Environment(\.displayScale) private var scale
    @Environment(\.effectExecution) private var execution
    @Environment(\.materialPreviewStyle) private var style
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive

    @State private var viewport: MaterialViewport?
    @State private var size = CGSize.zero
    @State private var held: (scene: Scene, pose: CameraPose)?
    @State private var move: Move?
    @State private var interaction: UInt = 0
    @State private var drawing: Drawing?
    @State private var attempt: UInt = 0

    @FocusState private var focused: Bool
    @GestureState private var drag: UInt?
    @GestureState private var zoom: UInt?

    private let subject: MaterialSubject
    private let stage: Stage
    private let session: MaterialEditing.Session?
    private var selection: (@MainActor (Result<MaterialViewport.Selection?, RenderingError>) -> Void)?

    public init(_ program: MaterialProgram, stage: Stage = Stage()) { self.init(.program(program), stage: stage, session: nil, selection: nil) }
    public init(_ design: MaterialDesign, stage: Stage = Stage()) { self.init(.design(design, nil), stage: stage, session: nil, selection: nil) }

    init(_ subject: MaterialSubject, stage: Stage, session: MaterialEditing.Session?, selection: (@MainActor (Result<MaterialViewport.Selection?, RenderingError>) -> Void)?) {
        (self.subject, self.stage, self.session, self.selection) = (subject, stage, session, selection)
    }

    public consuming func onSelection(_ action: @escaping @MainActor (Result<MaterialViewport.Selection?, RenderingError>) -> Void) -> Self {
        selection = action
        return self
    }

    public var body: some View {
        let scene = self.scene
        let camera: (scene: Scene, pose: CameraPose)? =
            switch (scene, held) {
            case (let next?, let previous?) where next.keepsCamera(from: previous.scene): (next, previous.pose)
            default: nil
            }
        let request = scene.flatMap { request(for: $0, camera: camera?.pose) }
        let frame = drawing.flatMap { request?.scene == $0.request.scene ? $0 : nil }
        let current = frame.flatMap { $0.request == request ? $0 : nil }
        let work = current?.failure == nil ? request : nil
        let error: RenderingError? =
            switch scene {
            case _ where subject.library.device == nil: .unavailable(.commandQueue)
            case nil: .unmet(.parameters)
            case .some: current?.failure
            }
        let active = isEnabled && appearsActive
        let usable = active && frame != nil && (move != nil || frame?.presented?.pose != nil)
        let (token, target, acknowledged) = (interaction, current?.id, current?.acknowledged)
        let read = active ? current?.tap?.id : nil
        let dragging = DragGesture().updating($drag) { _, marker, _ in marker = marker ?? token }.onChanged { value in change(token, marker: drag, travel: value.translation) }.onEnded { value in
            change(token, marker: drag, travel: value.translation, ended: true)
        }
        let magnifying = MagnifyGesture().updating($zoom) { _, marker, _ in marker = marker ?? token }.onChanged { value in change(token, marker: zoom, share: value.magnification) }.onEnded { value in
            change(token, marker: zoom, share: value.magnification, ended: true)
        }
        let preview = display(frame, error: error, rendering: request != nil, usable: usable).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect).onGeometryChange(
            for: CGSize.self, of: \.size
        ) { measured in size = measured }.focusable(usable, interactions: .edit).focused($focused)
        func interrupted(_ active: KeyPath<Move, Bool>) -> (UInt?, UInt?) -> Void {
            { previous, next in
                switch next {
                case nil where move?[keyPath: active] == true: cancel(previous)
                default: break
                }
            }
        }
        let draggable = preview.gesture(dragging, isEnabled: usable).onChange(of: drag, interrupted(\.isDragging))
        let movable = draggable.simultaneousGesture(magnifying, isEnabled: usable).onChange(of: zoom, interrupted(\.isZooming))
        let doubleTap = usable ? TapGesture(count: 2).onEnded { reset(token) } : nil
        let tap = SpatialTapGesture().onEnded { value in select(at: value.location, in: target, token: token) }
        let controlled = movable.simultaneousGesture(doubleTap.exclusively(before: tap), isEnabled: usable || active && selection != nil && acknowledged != nil).onFieldKey([
            .leftArrow, .rightArrow, .upArrow, .downArrow
        ]) { press in usable && press.heldModifiers.isEmpty && turn(press.key, in: token) }.onFieldKey(["+", "="]) { press in
            usable && (press.heldModifiers.isEmpty || press.heldModifiers == .shift) && magnify(by: style.zoom, in: token)
        }.onFieldKey(["-"]) { press in usable && press.heldModifiers.isEmpty && magnify(by: 1 / style.zoom, in: token) }.onFieldKey(["0"], phases: .down) { press in
            usable && press.heldModifiers.isEmpty && reset(token)
        }.onFieldKey([.escape], phases: .down) { press in press.heldModifiers.isEmpty && cancel(token) }
        let owner = usable && focused ? token : nil
        let escape: @MainActor () -> Bool = { cancel(token) }
        let fitted = controlled.aspectRatio(CGFloat(max(1, stage.framing.count)), contentMode: .fit).onChange(of: owner) { prior, _ in cancel(prior) }
        let interactive = fitted.escapeAction(owner != nil && move != nil ? escape : nil)
        return interactive.onChange(of: scene) {
            retire()
            held = camera
        }.task(id: work) {
            switch work {
            case let work? where !Task.isCancelled: await draw(work)
            case nil where request == nil && !Task.isCancelled: drawing = nil
            default: break
            }
        }.modifier(
            MaterialImages(subject: session == nil ? subject : nil) { _ in
                switch drawing {
                case let frame?: _ = await refreshed(frame.id)
                case nil: break
                }
            }
        ).task(id: read) { await readSelection(read) }.onDisappear {
            retire()
            (drawing, viewport) = (nil, nil)
        }
    }

    private func display(_ frame: Drawing?, error: RenderingError?, rendering: Bool, usable: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if let frame, let content = frame.content { surface(content, for: frame.id, usable: usable) }
            switch error {
            case _ where stage.framing.count == 0: ContentUnavailableView(LocalizedStringResource("No views selected", bundle: .module), systemImage: "photo.on.rectangle.angled")
            case let error?:
                VStack {
                    MaterialFailure(error: error, isBrief: frame?.presented != nil)
                    if !error.refusesResubmission, let id = frame?.id { Button(LocalizedStringResource("Retry", bundle: .module)) { attempt &+= drawing?.id == id ? 1 : 0 } }
                }
            case nil where rendering && frame?.presented == nil:
                ProgressView { Text("Rendering material", bundle: .module) }.frame(maxWidth: .infinity, maxHeight: .infinity).transition(OpacityTransition().respectingPolicy())
            case nil: EmptyView()
            }
        }
    }

    // --- [CAMERA] ----------------------------------------------------------------------

    private func change(_ token: UInt, marker: UInt?, travel: CGSize? = nil, share: CGFloat? = nil, ended: Bool = false) {
        let active = move ?? drawing?.presented?.pose.map { Move(anchor: $0, radiansPerPoint: style.orbit.radians / Double(size.height)) }
        let joined = travel != nil ? move?.isDragging : move?.isZooming
        switch (active, drawing?.request.scene) {
        case (var next?, let scene?) where token == interaction && (marker ?? token) == token && isEnabled && appearsActive && (!ended || joined == true) && next.radiansPerPoint.isFinite:
            focused = true
            drawing?.tap = nil
            (next.travel, next.zoom) = (travel ?? next.travel, share.map(Double.init) ?? next.zoom)
            (next.isDragging, next.isZooming) = (travel == nil ? next.isDragging : !ended, share == nil ? next.isZooming : !ended)
            switch next.pose {
            case nil: retire()
            case .some where next.isDragging || next.isZooming: move = next
            case let pose?:
                held = next.travel == .zero && next.zoom == 1 ? held : (scene, pose)
                retire()
            }
        default: break
        }
    }

    private func retire() {
        move = nil
        interaction &+= 1
        drawing?.tap = nil
    }

    @discardableResult private func cancel(_ token: UInt?) -> Bool {
        switch move {
        case .some where token == interaction:
            retire()
            return true
        default: return false
        }
    }

    @discardableResult private func reset(_ token: UInt) -> Bool {
        switch move?.anchor ?? drawing?.presented?.pose {
        case .some where token == interaction && isEnabled && appearsActive:
            retire()
            held = nil
            return true
        default: return false
        }
    }

    private func adjust(_ token: UInt, _ transform: (CameraPose) -> CameraPose) -> Bool {
        switch (drawing?.request.scene, held?.pose ?? drawing?.presented?.pose) {
        case (let scene?, let pose?) where token == interaction && move == nil && isEnabled && appearsActive:
            held = (scene, transform(pose))
            drawing?.tap = nil
            return true
        default: return false
        }
    }

    @discardableResult private func turn(_ key: KeyEquivalent, in token: UInt) -> Bool {
        let direction: SIMD2<Double> =
            switch key {
            case .leftArrow: [-1, 0]
            case .rightArrow: [1, 0]
            case .upArrow: [0, -1]
            case .downArrow: [0, 1]
            default: .zero
            }
        return style.turn.radians.isFinite && adjust(token) { $0.orbited(by: direction * style.turn.radians, vertical: $0.up) }
    }

    @discardableResult private func magnify(by share: Double, in token: UInt) -> Bool {
        let factor = 1 / share
        return factor > 0 && factor.isFinite && adjust(token) { $0.dollied(by: factor) }
    }

    // --- [SELECTION] -------------------------------------------------------------------

    private func select(at point: CGPoint, in id: UUID?, token: UInt) {
        switch drawing {
        case let frame? where frame.id == id && token == interaction && move == nil && isCurrent(frame):
            focused = frame.presented?.pose != nil
            let x = point.x / size.width
            let y = point.y / size.height
            switch frame.acknowledged?.texture {
            case let texture? where selection != nil && (0..<1).contains(x) && (0..<1).contains(y): drawing?.tap = (UUID(), SIMD2(Int(x * CGFloat(texture.width)), Int(y * CGFloat(texture.height))))
            default: break
            }
        default: break
        }
    }

    private func readSelection(_ id: UUID?) async {
        switch (drawing?.id, drawing?.tap, drawing?.acknowledged, selection) {
        case (let owner?, let tap?, let picture?, let selection?) where tap.id == id && !Task.isCancelled:
            let result = await Result { () async throws(RenderingError) in try await picture.selection(at: tap.pixel) }
            switch await refreshed(owner) {
            case let current? where current.tap?.id == tap.id:
                drawing?.tap = nil
                (current.acknowledged == picture ? selection : nil)?(result)
            default: break
            }
        case (_, .some, _, _) where !appearsActive || !isEnabled: drawing?.tap = nil
        default: break
        }
    }

    // --- [DRAWING] ---------------------------------------------------------------------

    private var scene: Scene? {
        let thickness = stage.form == .tile ? style.tileThickness : 0
        let rounding = stage.form == .cube ? style.cubeRounding : 0
        let valid = stage.meters.map { $0.isFinite && $0 > 0 } ?? true
        return valid && thickness.isFinite && rounding.isFinite && style.relief.isFinite && style.quality.scale.isFinite
            ? Scene(
                subject: subject, document: session?.document.identity, stage: stage, lighting: studio.map { Lighting(studio: $0, revision: $0.revision) }, focus: style.focus, thickness: thickness,
                relief: style.relief, rounding: rounding, cells: stage.form == .tile ? 0 : style.cells) : nil
    }

    private func request(for scene: Scene, camera: CameraPose?) -> Request? {
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        let fitted = subject.library.device.flatMap { Self.fitted(pixels, of: stage.framing.count, within: $0.maximumTexture2DExtent) }
        let pose = drawing?.request.scene == scene ? move?.pose ?? camera : camera
        return fitted.map { Request(scene: scene, size: $0, pose: pose, quality: style.quality, isIdentified: selection != nil, attempt: attempt) }
    }

    static func fitted(_ pixels: CGSize, of count: Int, within limit: Int) -> SIMD2<Int>? {
        func extent(_ value: CGFloat) -> Int { value.isFinite && value > 0 ? min(limit, Int(exactly: value.rounded(.down)) ?? limit) : 0 }
        let (width, height) = (extent(pixels.width), extent(pixels.height))
        return count > 0 && width >= count && height > 0 ? SIMD2(width - width % count, height) : nil
    }

    private func isCurrent(_ frame: Drawing) -> Bool {
        let scene = frame.request.scene
        let live = !Task.isCancelled && scene.lighting?.revision == studio?.revision && scene.lighting?.studio === studio && scene.document == session?.document.identity
        return switch (session, frame.source) {
        case (let session?, .design(let design, _)): live && session.subject(design) == frame.source
        default: live
        }
    }

    private func draw(_ request: Request) async {
        let scene = request.scene
        let prior = drawing.flatMap { $0.request.scene == scene ? $0 : nil }
        let source: MaterialSubject
        switch scene.subject {
        case .design(_, nil) where session != nil:
            drawing = nil
            return
        case .design(let design, nil):
            switch prior?.source {
            case let known?: source = known
            case nil:
                drawing = nil
                source = .design(design, await design.observedRevision())
            }
        case .program, .design: source = scene.subject
        }
        let frame = Drawing(request: request, source: source, last: prior?.last, isPresented: prior?.isPresented ?? false)
        let (id, previous) = (frame.id, frame.last?.picture)
        do throws(RenderingError) {
            try RenderingError.require(isCurrent(frame), .cancelled)
            drawing = frame
            let renderer = viewport ?? MaterialViewport()
            viewport = renderer
            try await renderer.draw(
                [try await scene.shape(using: source)], request.pose.map(MaterialViewport.Framing.pose) ?? scene.stage.framing, through: scene.focus, by: scene.lighting?.studio, width: request.size.x,
                height: request.size.y, quality: request.quality, isIdentified: request.isIdentified, after: previous
            ) { @MainActor picture in await accept(.success(picture), for: id) }
        } catch { await accept(.failure(error), for: id) }
    }

    private func refreshed(_ id: UUID) async -> Drawing? {
        func current() -> Drawing? { drawing.flatMap { $0.id == id && isCurrent($0) ? $0 : nil } }
        let source = current()?.source
        let observed: MaterialSubject? =
            switch (source, session) {
            case (.design(let design, _)?, let session?): await session.observe(design)
            case (.design(let design, _)?, nil): .design(design, await design.observedRevision())
            default: source
            }
        switch current() {
        case let frame? where observed != frame.source:
            retire()
            (drawing, attempt) = (nil, attempt &+ 1)
            return nil
        case let frame: return frame
        }
    }

    private func accept(_ result: Result<MaterialViewport.Picture, RenderingError>, for id: UUID) async {
        switch await refreshed(id) {
        case let frame? where frame.failure == nil:
            switch result {
            case .success(let picture): drawing?.candidate = picture
            case .failure(let error): drawing?.failure = error
            }
        default: break
        }
    }

    private func surface(_ content: (id: UUID, picture: MaterialViewport.Picture), for id: UUID, usable: Bool) -> some View {
        let picture = content.picture
        let encode = { @Sendable (graph: inout PassGraph, drawing: SurfaceDrawing<MaterialViewport.Picture>) throws(RenderingError) in
            let color = ImagePresentation.ColorMapping(from: shading_color_pixel(space: .extendedLinearSRGB), to: shading_color_pixel(space: drawing.frame.context.destination))
            graph.retain(drawing.state)
            try graph.encode(ImagePresentation(blend: .disabled).passes(drawing.state.texture, into: drawing.target, color: color))
        }
        let program: MetalSurfaceProgram<MaterialViewport.Picture> = execution.map { policy in .encoder(on: policy, encode) } ?? .encoder(encode)
        let token = interaction
        let surface = MetalSurface(
            MetalSurfaceContent(state: picture, program: program, cadence: .demand, device: picture.texture.device), configuration: .init(minimumResolution: 1),
            onPresentation: { sample in
                switch (sample, drawing) {
                case (nil, let frame?) where frame.last?.picture == picture && frame.last?.id == content.id:
                    drawing?.isPresented = false
                    drawing?.tap = nil
                case (let sample?, let frame?)
                where frame.id == id && isCurrent(frame) && sample.state == picture && sample.presented != nil && (frame.failure == nil || frame.content?.picture == picture):
                    drawing?.last = (content.id, sample.state)
                    drawing?.isPresented = true
                    drawing?.tap = frame.last?.picture == picture ? frame.tap : nil
                default: break
                }
            },
            onStatusChange: { status in
                switch (status.error, drawing) {
                case (let error?, let frame?) where frame.id == id && frame.content?.picture == picture && isCurrent(frame):
                    drawing?.candidate = nil
                    drawing?.tap = nil
                    drawing?.failure = error
                default: break
                }
            })
        return surface.pointerStyle(usable ? (move == nil ? .grabIdle : .grabActive) : nil).accessibilityElement(children: .ignore).accessibilityLabel(Text("Rendered material", bundle: .module))
            .accessibilityValue(Text(stage.form.title)).accessibilityIgnoresInvertColors().accessibilityActions {
                if usable {
                    Button(LocalizedStringResource("Turn left", bundle: .module)) { turn(.leftArrow, in: token) }
                    Button(LocalizedStringResource("Turn right", bundle: .module)) { turn(.rightArrow, in: token) }
                    Button(LocalizedStringResource("Turn up", bundle: .module)) { turn(.upArrow, in: token) }
                    Button(LocalizedStringResource("Turn down", bundle: .module)) { turn(.downArrow, in: token) }
                    Button(LocalizedStringResource("Zoom in", bundle: .module)) { magnify(by: style.zoom, in: token) }
                    Button(LocalizedStringResource("Zoom out", bundle: .module)) { magnify(by: 1 / style.zoom, in: token) }
                    Button(LocalizedStringResource("Reset view", bundle: .module)) { reset(token) }
                }
            }
    }
}

enum MaterialSubject: Equatable, Sendable {
    case design(MaterialDesign, MaterialDesign.Revision?)
    case program(MaterialProgram)

    var design: MaterialDesign? {
        switch self {
        case .design(let design, _): design
        case .program: nil
        }
    }

    var library: MaterialLibrary {
        switch self {
        case .design(let design, _): design.library
        case .program(let program): program.library
        }
    }

    var program: MaterialProgram {
        get async throws(RenderingError) {
            try RenderingError.require(library.device != nil, .unavailable(.commandQueue))
            try RenderingError.checkCancellation()
            return switch self {
            case .program(let program): program
            case .design(let design, let revision?): try await design.program(for: revision)
            case .design(let design, nil): try await design.program
            }
        }
    }

    var observed: Self {
        switch self {
        case .design(let design, _): .design(design, design.compilationRevision)
        case .program: self
        }
    }

    var isCurrent: Bool {
        switch self {
        case .design(_, nil), .program: true
        case .design: self == observed
        }
    }

    static func == (one: Self, other: Self) -> Bool {
        switch (one, other) {
        case (.design(let one, let first), .design(let other, let second)): one === other && first == second
        case (.program(let one), .program(let other)): one === other
        case (.design, .program), (.program, .design): false
        }
    }
}

struct MaterialImages: ViewModifier {
    @State private var failure: FileError?

    let subject: MaterialSubject?
    let refresh: @MainActor (MaterialDesign) async -> Void

    func body(content: Content) -> some View {
        let design = subject?.design
        content.overlay(alignment: .bottom) { failure.map { MaterialFailure(error: $0, isBrief: true) } }.task(id: design.map(ObjectIdentifier.init)) {
            failure = nil
            let files = design?.images.compactMap(\.url) ?? []
            switch design {
            case let design? where !files.isEmpty && design.library.device != nil:
                await files.withSecurityScope {
                    await FileEvent.changes(of: files).results().forEach { result in
                        switch result {
                        case _ where Task.isCancelled: break
                        case .success: await refresh(design)
                        case .failure(let error): failure = error
                        }
                    }
                }
            default: break
            }
        }
    }
}
