internal import Effects
internal import Foundation
internal import Imaging
public import ImagingLayout
public import Materials
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialPreview: View {
    public enum Form: Hashable, Sendable {
        case tile
        case sphere
        case cube

        fileprivate func shape(of surface: MaterialSurface, spanning meters: Float) -> MaterialScene.Shape {
            var shape: MaterialScene.Shape
            switch self {
            case .tile:
                shape = MaterialScene.Shape(surface, as: .plane)
                shape.thickness = 0.06 * meters
            case .sphere:
                shape = MaterialScene.Shape(surface, as: .sphere)
                shape.size = SIMD2(repeating: .pi * meters)
            case .cube:
                shape = MaterialScene.Shape(surface, as: .cube)
                shape.size = SIMD2(3, 2) * meters
            }
            return shape
        }
    }

    private struct Stage: Equatable, Sendable {
        let form: Form
        let meters: Float?
        let views: [material_view]
    }

    private struct Request: Equatable, Sendable {
        let subject: MaterialSubject
        let stage: Stage
        let pose: CameraPose?
        let focus: imaging_lens_focus
        let quality: MaterialViewport.Quality
        let studio: ObjectIdentifier?
        let lighting: UInt64?
        let size: SIMD2<Int>?
        let attempt: Int

        func shape() async throws(RenderingError) -> MaterialScene.Shape {
            let program = try await subject.program
            let width = stage.meters ?? program.width
            return stage.form.shape(of: .program(program, extent: SIMD2(repeating: width)), spanning: width)
        }
    }

    @Environment(\.displayScale) private var scale

    @State private var viewport = MaterialViewport()
    @State private var held: CameraPose?
    @State private var anchor: CameraPose?
    @State private var isVoided = false
    @State private var picture: MaterialViewport.Picture?
    @State private var presented: MaterialViewport.Picture?
    @State private var failure: (request: Request, error: RenderingError)?
    @State private var attempt = 0

    @GestureState private var travel: CGSize?
    @GestureState private var magnification: CGFloat?

    private let subject: MaterialSubject
    private let stage: Stage
    private let focus: imaging_lens_focus
    private let studio: Studio?
    private let quality: MaterialViewport.Quality

    public init(
        _ program: MaterialProgram, as form: Form = .tile, spanning meters: Float? = nil, seen views: [material_view] = [.face], through focus: imaging_lens_focus = imaging_lens_focus(),
        by studio: Studio? = nil, quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) { self.init(.program(program), as: form, spanning: meters, seen: views, through: focus, by: studio, quality: quality) }

    public init(
        _ design: MaterialDesign, as form: Form = .tile, spanning meters: Float? = nil, seen views: [material_view] = [.face], through focus: imaging_lens_focus = imaging_lens_focus(),
        by studio: Studio? = nil, quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) { self.init(.design(design, nil), as: form, spanning: meters, seen: views, through: focus, by: studio, quality: quality) }

    init(
        _ subject: MaterialSubject, as form: Form, spanning meters: Float?, seen views: [material_view], through focus: imaging_lens_focus = imaging_lens_focus(), by studio: Studio?,
        quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) { (self.subject, stage, self.focus, self.studio, self.quality) = (subject, Stage(form: form, meters: meters, views: views), focus, studio, quality) }

    public var body: some View {
        let isSingle = stage.views.count == 1
        GeometryReader { geometry in
            let height = geometry.size.height
            let request = request(filling: geometry.size)
            let error: RenderingError? = subject.library.device == nil ? .unavailable(.commandQueue) : failure.flatMap { failure in failure.request == request ? failure.error : nil }
            ZStack(alignment: .bottom) {
                picture.map(surface)
                error.map { error in
                    VStack {
                        MaterialFailure(error: error, isBrief: picture != nil)
                        error.refusesResubmission ? nil : Button(LocalizedStringResource("Retry", bundle: .module)) { attempt += 1 }
                    }
                }
                presented == nil && error == nil && request.size != nil ? ProgressView { Text("Rendering material", bundle: .module) }.frame(maxWidth: .infinity, maxHeight: .infinity) : nil
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect).gesture(
                DragGesture().updating($travel) { value, travel, _ in travel = value.translation }.onEnded { value in held = moved(by: value.translation, over: height) }, isEnabled: isSingle
            ).simultaneousGesture(
                MagnifyGesture().updating($magnification) { value, magnification, _ in magnification = value.magnification }.onEnded { value in held = moved(magnifying: value.magnification) },
                isEnabled: isSingle
            ).onTapGesture(count: 2, perform: reset).onChange(of: isMoving) { (anchor, isVoided) = (isMoving ? presented?.pose : nil, false) }.task(id: request) { await draw(request) }
        }.aspectRatio(CGFloat(max(1, stage.views.count)), contentMode: .fit).focusable(isSingle).onMoveCommand(perform: turn).onKeyPress(characters: ["+", "=", "-", "0"]) { press in
            press.characters == "0" ? reset() : zoom(by: press.characters == "-" ? 0.8 : 1.25)
            return .handled
        }.onKeyPress(.escape) {
            isVoided = isMoving
            return isMoving ? .handled : .ignored
        }.accessibilityActions {
            Button(LocalizedStringResource("Turn left", bundle: .module)) { turn(.left) }
            Button(LocalizedStringResource("Turn right", bundle: .module)) { turn(.right) }
            Button(LocalizedStringResource("Zoom in", bundle: .module)) { zoom(by: 1.25) }
            Button(LocalizedStringResource("Zoom out", bundle: .module)) { zoom(by: 0.8) }
            Button(LocalizedStringResource("Reset view", bundle: .module), action: reset)
        }.onChange(of: stage, reset)
    }

    // --- [CAMERA]

    private var isMoving: Bool { travel != nil || magnification != nil }

    private func moved(by travel: CGSize = .zero, over height: CGFloat = 1, magnifying share: CGFloat = 1) -> CameraPose? {
        let angles = SIMD2(Double(travel.width), Double(travel.height)) * (.pi / Double(max(1, height)))
        return isVoided ? held : (held ?? anchor ?? presented?.pose).map { pose in pose.orbited(by: angles, vertical: pose.up).dollied(by: 1 / Double(share)) }
    }

    private func reset() { (held, isVoided) = (nil, isMoving) }
    private func zoom(by share: CGFloat) { held = moved(magnifying: share) }

    private func turn(_ direction: MoveCommandDirection) {
        let step: CGSize =
            switch direction {
            case .left: CGSize(width: -1, height: 0)
            case .right: CGSize(width: 1, height: 0)
            case .up: CGSize(width: 0, height: -1)
            case .down: CGSize(width: 0, height: 1)
            @unknown default: .zero
            }
        held = moved(by: step, over: 12)
    }

    private func request(filling size: CGSize) -> Request {
        let pose = isMoving ? moved(by: travel ?? .zero, over: size.height, magnifying: magnification ?? 1) : held
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        return Request(
            subject: subject, stage: stage, pose: stage.views.count == 1 ? pose : nil, focus: focus, quality: quality, studio: studio.map(ObjectIdentifier.init), lighting: studio?.revision,
            size: subject.library.device.flatMap { device in Self.fitted(pixels, of: stage.views.count, within: device.maximumTexture2DExtent) }, attempt: attempt)
    }

    static func fitted(_ pixels: CGSize, of count: Int, within limit: Int) -> SIMD2<Int>? {
        let shots = max(1, count)
        let shot = min(pixels.width / CGFloat(shots), CGFloat(limit / shots)).rounded(.down)
        let height = min(pixels.height, CGFloat(limit)).rounded(.down)
        return count > 0 && pixels.width.isFinite && pixels.height.isFinite && min(shot, height) >= 1 ? SIMD2(Int(shot) * shots, Int(height)) : nil
    }

    // --- [DRAWING]

    private func draw(_ request: Request) async {
        let isRefused = failure.map { failure in failure.request == request && failure.error.refusesResubmission } ?? false
        switch request.size {
        case nil: (picture, presented) = (nil, nil)
        case .some where isRefused: ()
        case let size?:
            do throws(RenderingError) {
                try await viewport.draw(
                    [try await request.shape()], request.pose.map(MaterialViewport.Framing.pose) ?? .views(request.stage.views), through: request.focus, by: studio, width: size.x, height: size.y,
                    quality: request.quality
                ) { @MainActor drawn in (picture, failure) = (drawn, nil) }
            } catch { failure = Task.isCancelled ? failure : (request, error) }
        }
    }

    private func surface(_ picture: MaterialViewport.Picture) -> some View {
        let program: MetalSurfaceProgram<MaterialViewport.Picture> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
            let color = ImagePresentation.ColorMapping(from: shading_color_pixel(space: .extendedLinearSRGB), to: shading_color_pixel(space: drawing.frame.context.destination))
            graph.retain(drawing.state)
            try graph.encode(ImagePresentation(blend: .disabled).passes(drawing.state.texture, into: drawing.target, color: color))
        }
        return MetalSurface(
            MetalSurfaceContent(state: picture, program: program, cadence: .demand, device: picture.texture.device),
            onPresentation: { shown in presented = shown?.presented == nil ? presented : shown?.state }
        ).fallback { status in status.error.map { error in MaterialFailure(error: error) } }.accessibilityLabel(Text("Rendered material", bundle: .module)).accessibilityIgnoresInvertColors()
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
            switch self {
            case .design(let design, _): try await design.program
            case .program(let program): program
            }
        }
    }

    var isCurrent: Bool {
        switch self {
        case .design(let design, let revision): design.compilationRevision == revision
        case .program: true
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
