internal import Concurrency
internal import Effects
internal import Encoding
public import Foundation
internal import Imaging
public import ImagingLayout
internal import Interface
public import Materials
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var materialPreviewStyle = MaterialPreview.Style()
    @Entry public var materialPreviewAngles: [(name: LocalizedStringResource, view: material_view)] = [(.face, .face), (.grazing, .grazing), (.closeUp, .close), (.corner, .corner)]
}

public struct MaterialPreview: View {
    public enum Form: Hashable, Sendable {
        case tile
        case sphere
        case cube

        fileprivate func shape(of surface: MaterialSurface, spanning meters: Float, thickness: Float) -> MaterialScene.Shape {
            switch self {
            case .tile: .init([surface], as: .plane, thickness: thickness * meters)
            case .sphere: .init([surface], as: .sphere, size: SIMD2(repeating: .pi * meters))
            case .cube: .init([surface], as: .cube, size: SIMD2(3, 2) * meters)
            }
        }
    }

    @MemberwiseInit(.public) public struct Stage: Equatable, Sendable {
        public var form: Form = .tile
        public var meters: Float? = nil
        public var views: [material_view] = [.face]
    }

    @MemberwiseInit(.public) public struct Style: Sendable {
        public var focus: imaging_lens_focus = imaging_lens_focus()
        public var quality: MaterialViewport.Quality = MaterialViewport.Quality()
        public var tileThickness: Float = 0.06
        public var turn: Angle = .degrees(15)
        public var zoom: Double = 1.25
        public var orbit: Angle = .degrees(180)
    }

    fileprivate struct Request: Equatable, Sendable {
        let subject: MaterialSubject
        let stage: Stage
        let pose: CameraPose?
        let focus: imaging_lens_focus
        let quality: MaterialViewport.Quality
        let studio: ObjectIdentifier?
        let lighting: UInt64?
        let size: SIMD2<Int>?
        let attempt: UUID
        let thickness: Float

        func shape(using source: MaterialSubject) async throws(RenderingError) -> MaterialScene.Shape {
            let program = try await source.program
            let width = stage.meters ?? program.width
            try RenderingError.require(width > 0 && width.isFinite && (stage.form != .tile || thickness >= 0 && (width * thickness).isFinite), .parameters)
            let shape = stage.form.shape(of: .program(program, extent: SIMD2(repeating: width)), spanning: width, thickness: thickness)
            try RenderingError.require(shape.size.x.isFinite && shape.size.y.isFinite, .parameters)
            return shape
        }
    }

    @MainActor @Observable fileprivate final class Drawing {
        let request: Request
        let source: MaterialSubject
        var picture: MaterialViewport.Picture?
        var presented: MaterialViewport.Picture?
        var failure: RenderingError?
        var surfaceError: RenderingError?

        init(_ request: Request) { (self.request, source) = (request, request.subject.observed) }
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
            return angles.x.isFinite && angles.y.isFinite && zoom.isFinite && zoom > 0 && (1 / zoom).isFinite ? anchor.orbited(by: angles, vertical: anchor.up).dollied(by: 1 / zoom) : nil
        }
    }

    @Environment(MaterialEditing.Session.self) private var session: MaterialEditing.Session?
    @Environment(Studio.self) private var studio: Studio?
    @Environment(\.displayScale) private var scale
    @Environment(\.materialPreviewStyle) private var style
    @Environment(\.isEnabled) private var isEnabled

    @State private var viewport = MaterialViewport()
    @State private var held: CameraPose?
    @State private var move: Move?
    @State private var interaction = UUID()
    @State private var drawing: Drawing?
    @State private var attempt = UUID()

    @GestureState private var drag: UUID?
    @GestureState private var zoom: UUID?

    private let subject: MaterialSubject
    private let stage: Stage

    public init(_ program: MaterialProgram, stage: Stage = Stage()) { self.init(.program(program), stage: stage) }
    public init(_ design: MaterialDesign, stage: Stage = Stage()) { self.init(.design(design, nil), stage: stage) }

    init(_ subject: MaterialSubject, stage: Stage) { (self.subject, self.stage) = (subject, stage) }

    public var body: some View {
        let single = isEnabled && stage.views.count == 1
        let preview = GeometryReader { geometry in
            let height = geometry.size.height
            let request = request(filling: geometry.size)
            let frame = drawing.flatMap { frame in frame.request == request ? frame : nil }
            let error: RenderingError? = subject.library.device == nil ? .unavailable(.commandQueue) : frame?.surfaceError ?? frame?.failure
            let usable = single && (move != nil || frame?.presented?.pose != nil)
            let token = interaction
            let dragging = DragGesture().updating($drag) { _, marker, _ in marker = marker ?? token }.onChanged { value in change(drag ?? token, over: height, travel: value.translation) }.onEnded {
                value in change(drag ?? token, over: height, travel: value.translation, ended: true)
            }
            let magnifying = MagnifyGesture().updating($zoom) { _, marker, _ in marker = marker ?? token }.onChanged { value in change(zoom ?? token, over: height, share: value.magnification) }
                .onEnded { value in change(zoom ?? token, over: height, share: value.magnification, ended: true) }
            let preview = display(frame, error: error, hasSize: request.size != nil).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
            let movable = preview.gesture(dragging, isEnabled: usable).simultaneousGesture(magnifying, isEnabled: usable)
            let resettable = movable.simultaneousGesture(TapGesture(count: 2).onEnded { reset() }, isEnabled: single)
            resettable.onChange(of: drag) { previous, current in released(previous, current, during: \.isDragging) }.onChange(of: zoom) { previous, current in
                released(previous, current, during: \.isZooming)
            }.task(id: request) { await draw(request) }
        }.aspectRatio(CGFloat(max(1, stage.views.count)), contentMode: .fit).focusable(single)
        let moves: ((MoveCommandDirection) -> Void)? = single ? { direction in turn(direction) } : nil
        let controlled = preview.onMoveCommand(perform: moves).onKeyPress(characters: CharacterSet(charactersIn: "+=-0")) { press in
            switch press.characters {
            case _ where !single || !press.modifiers.subtracting([.shift, .numericPad]).isEmpty: return .ignored
            case "0": reset()
            case "-": magnify(by: 1 / style.zoom)
            default: magnify(by: style.zoom)
            }
            return .handled
        }.onKeyPress(.escape) {
            switch move {
            case .some:
                cancel()
                return .handled
            case nil: return .ignored
            }
        }
        return controlled.accessibilityActions {
            single
                ? Group {
                    Button(LocalizedStringResource("Turn left", bundle: .module)) { turn(.left) }
                    Button(LocalizedStringResource("Turn right", bundle: .module)) { turn(.right) }
                    Button(LocalizedStringResource("Turn up", bundle: .module)) { turn(.up) }
                    Button(LocalizedStringResource("Turn down", bundle: .module)) { turn(.down) }
                    Button(LocalizedStringResource("Zoom in", bundle: .module)) { magnify(by: style.zoom) }
                    Button(LocalizedStringResource("Zoom out", bundle: .module)) { magnify(by: 1 / style.zoom) }
                    Button(LocalizedStringResource("Reset view", bundle: .module), action: reset)
                } : nil
        }.onChange(of: stage) { reset() }.onChange(of: subject) { reset() }.onChange(of: isEnabled) { cancel() }.onDisappear {
            cancel()
            drawing = nil
        }
    }

    private func display(_ frame: Drawing?, error: RenderingError?, hasSize: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if let frame, let picture = frame.picture { surface(picture, for: frame) }
            if let error {
                VStack {
                    MaterialFailure(error: error, isBrief: frame?.presented != nil)
                    if !error.refusesResubmission { Button(LocalizedStringResource("Retry", bundle: .module)) { attempt = UUID() } }
                }
            } else if hasSize, frame?.presented == nil {
                ProgressView { Text("Rendering material", bundle: .module) }.frame(maxWidth: .infinity, maxHeight: .infinity).transition(OpacityTransition().respectingPolicy())
            }
        }
    }

    // --- [CAMERA]

    private func change(_ token: UUID, over height: CGFloat, travel: CGSize? = nil, share: CGFloat? = nil, ended: Bool = false) {
        let initial = drawing?.presented?.pose.map { pose in Move(anchor: pose, radiansPerPoint: style.orbit.radians / Double(height)) }
        switch move ?? initial {
        case var next? where interaction == token && isEnabled && height.isFinite && height > 0 && next.radiansPerPoint.isFinite && (!ended || move != nil):
            (next.travel, next.zoom) = (travel ?? next.travel, share.map(Double.init) ?? next.zoom)
            (next.isDragging, next.isZooming) = (travel == nil ? next.isDragging : !ended, share == nil ? next.isZooming : !ended)
            switch next.pose {
            case nil: cancel()
            case .some where next.isDragging || next.isZooming: move = next
            case let pose?:
                held = next.travel == .zero && next.zoom == 1 ? held : pose
                cancel()
            }
        default: ()
        }
    }

    private func released(_ previous: UUID?, _ current: UUID?, during gesture: KeyPath<Move, Bool>) {
        switch move {
        case let move? where previous == interaction && current == nil && move[keyPath: gesture]: cancel()
        default: ()
        }
    }

    private func cancel() { (interaction, move) = (UUID(), nil) }
    private func reset() {
        cancel()
        held = nil
    }

    private func magnify(by share: Double) { held = move == nil && share.isFinite && share > 0 && (1 / share).isFinite ? (held ?? drawing?.presented?.pose)?.dollied(by: 1 / share) : held }

    private func turn(_ direction: MoveCommandDirection) {
        let step: SIMD2<Double> =
            switch direction {
            case .left: SIMD2(-1, 0)
            case .right: SIMD2(1, 0)
            case .up: SIMD2(0, -1)
            case .down: SIMD2(0, 1)
            @unknown default: .zero
            }
        held = move == nil && style.turn.radians.isFinite ? (held ?? drawing?.presented?.pose).map { pose in pose.orbited(by: step * style.turn.radians, vertical: pose.up) } : held
    }

    private func request(filling size: CGSize) -> Request {
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        return Request(
            subject: subject, stage: stage, pose: stage.views.count == 1 ? move?.pose ?? held : nil, focus: style.focus, quality: style.quality, studio: studio.map(ObjectIdentifier.init),
            lighting: studio?.revision, size: subject.library.device.flatMap { device in Self.fitted(pixels, of: stage.views.count, within: device.maximumTexture2DExtent) }, attempt: attempt,
            thickness: style.tileThickness.isFinite ? style.tileThickness : -1)
    }

    static func fitted(_ pixels: CGSize, of count: Int, within limit: Int) -> SIMD2<Int>? {
        let shots = max(1, count)
        let shot = min(pixels.width / CGFloat(shots), CGFloat(limit / shots)).rounded(.down)
        let height = min(pixels.height, CGFloat(limit)).rounded(.down)
        return switch (Int(exactly: shot), Int(exactly: height)) {
        case (let width?, let height?) where count > 0 && pixels.width.isFinite && pixels.height.isFinite && min(width, height) > 0 && width <= limit / count: SIMD2(width * count, height)
        default: nil
        }
    }

    // --- [DRAWING]

    private func draw(_ request: Request) async {
        switch request.size {
        case _ where Task.isCancelled: ()
        case nil: drawing = nil
        case .some where drawing?.request == request && drawing?.failure?.refusesResubmission == true: ()
        case let size?:
            let frame = Drawing(request)
            let source = frame.source
            drawing = frame
            do throws(RenderingError) {
                try await viewport.draw(
                    [try await request.shape(using: source)], request.pose.map(MaterialViewport.Framing.pose) ?? .views(request.stage.views), through: request.focus, by: studio, width: size.x,
                    height: size.y, quality: request.quality
                ) { @MainActor drawn in accept(frame) { latest in (latest.picture, latest.failure) = (drawn, nil) } }
            } catch { accept(frame) { latest in latest.failure = error } }
        }
    }

    private func accept(_ frame: Drawing, showing picture: MaterialViewport.Picture? = nil, _ update: (Drawing) -> Void) {
        switch frame.source {
        case _ where drawing !== frame || Task.isCancelled || frame.request.lighting != studio?.revision || frame.request.studio != studio.map(ObjectIdentifier.init): ()
        case _ where picture != nil && frame.picture != picture: ()
        case .design(let design, _) where !frame.source.isCurrent:
            session?.observe(design)
            (drawing, attempt) = (nil, UUID())
        default: update(frame)
        }
    }

    private func surface(_ picture: MaterialViewport.Picture, for frame: Drawing) -> some View {
        let program: MetalSurfaceProgram<MaterialViewport.Picture> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
            let color = ImagePresentation.ColorMapping(from: shading_color_pixel(space: .extendedLinearSRGB), to: shading_color_pixel(space: drawing.frame.context.destination))
            graph.retain(drawing.state)
            try graph.encode(ImagePresentation(blend: .disabled).passes(drawing.state.texture, into: drawing.target, color: color))
        }
        return MetalSurface(
            MetalSurfaceContent(state: picture, program: program, cadence: .demand, device: picture.texture.device),
            onPresentation: { shown in
                accept(frame, showing: picture) { latest in
                    switch shown {
                    case nil: latest.presented = nil
                    case let sample? where sample.state == picture && sample.presented.map({ time in time.isFinite && time > 0 }) == true: latest.presented = picture
                    default: ()
                    }
                }
            }, onStatusChange: { status in accept(frame, showing: picture) { latest in latest.surfaceError = status.error } }
        ).accessibilityLabel(Text("Rendered material", bundle: .module)).accessibilityIgnoresInvertColors()
    }
}

enum MaterialSubject: Equatable, Sendable {
    case design(MaterialDesign, MaterialDesign.Revision?)
    case program(MaterialProgram)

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
            switch self {
            case .program(let program): return program
            case .design(let design, let expected):
                let revision = design.compilationRevision
                try RenderingError.require(expected == nil || expected == revision, .cancelled)
                let program = try await design.program
                try RenderingError.require(!Task.isCancelled && design.compilationRevision == revision, .cancelled)
                return program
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
