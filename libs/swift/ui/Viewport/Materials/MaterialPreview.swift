internal import Effects
internal import Foundation
internal import Imaging
internal import Interface
public import Materials
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import Synchronization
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

    private enum Subject: Equatable, Sendable {
        case program(MaterialProgram)
        case design(MaterialDesign)

        static func == (one: Self, other: Self) -> Bool {
            switch (one, other) {
            case (.program(let one), .program(let other)): one === other
            case (.design(let one), .design(let other)): one === other
            case (.program, _), (.design, _): false
            }
        }
    }

    private final class Compiled: Sendable {
        private let latest = Mutex<(design: MaterialDesign, program: MaterialProgram)?>(nil)

        func program(of subject: Subject) async throws(RenderingError) -> MaterialProgram {
            switch (subject, latest.withLock(\.self)) {
            case (.program(let program), _): return program
            case (.design(let design), let known?) where known.design === design: return known.program
            case (.design(let design), _):
                let program = try await MaterialProgram(design)
                latest.withLock { held in held = (design, program) }
                return program
            }
        }
    }

    private struct Request: Equatable, Sendable {
        let subject: Subject
        let studio: ObjectIdentifier?
        let lighting: UInt64?
        let form: Form
        let framing: MaterialViewport.Framing
        let meters: Float?
        let width: Int
        let height: Int
        let quality: MaterialViewport.Quality
    }

    @Environment(\.displayScale) private var scale
    @State private var viewport = MaterialViewport()
    @State private var compiled = Compiled()
    @State private var width: Float?
    @State private var held: CameraPose?
    @State private var picture: MaterialViewport.Picture?
    @State private var failure: (request: Request, error: RenderingError)?
    @GestureState private var turn = SIMD2<Double>.zero
    @GestureState private var magnification: CGFloat = 1
    private let subject: Subject
    private let form: Form
    private let views: [material_view]
    private let meters: Float?
    private let studio: Studio?
    private let quality: MaterialViewport.Quality

    public init(
        _ program: MaterialProgram, as form: Form = .tile, spanning meters: Float? = nil, seen views: [material_view] = [.face], by studio: Studio? = nil,
        quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) { self.init(.program(program), as: form, spanning: meters, seen: views, by: studio, quality: quality) }

    public init(
        _ design: MaterialDesign, as form: Form = .tile, spanning meters: Float? = nil, seen views: [material_view] = [.face], by studio: Studio? = nil,
        quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) { self.init(.design(design), as: form, spanning: meters, seen: views, by: studio, quality: quality) }

    private init(_ subject: Subject, as form: Form, spanning meters: Float?, seen views: [material_view], by studio: Studio?, quality: MaterialViewport.Quality) {
        (self.subject, self.form, self.views, self.meters, self.studio, self.quality) = (subject, form, views, meters, studio, quality)
    }

    public var body: some View {
        GeometryReader { geometry in
            let request = request(filling: geometry.size)
            ZStack(alignment: .bottom) {
                picture.map(surface)
                switch (failure, picture) {
                case (let failure?, _): MaterialFailure(error: failure.error, isBrief: picture != nil)
                case (nil, nil): ProgressView { Text("Rendering material", bundle: .module) }.frame(maxWidth: .infinity, maxHeight: .infinity)
                case (nil, .some): EmptyView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect).gesture(orbit(over: geometry.size.height), isEnabled: views.count == 1).onTapGesture(count: 2) {
                held = nil
            }.task(id: request) {
                switch failure {
                case (let prior, let error)? where prior == request && error.refusesResubmission: return
                default: await draw(request)
                }
            }
        }.aspectRatio(CGFloat(max(1, views.count)), contentMode: .fit)
    }

    // --- [CAMERA]

    private var pose: CameraPose? {
        let reach = SIMD3(repeating: Double(meters ?? width ?? 1) / 2)
        return held ?? CameraPose(eye: SIMD3(0, 0, 1), target: .zero, up: SIMD3(0, 1, 0))?.fitted(to: BoundingBox(minimum: -reach, maximum: reach), aspect: 1)
    }

    private func orbit(over height: CGFloat) -> some Gesture {
        let drag = DragGesture().updating($turn) { value, turn, _ in turn = angles(value.translation, over: height) }
            .onEnded { value in held = moved(by: angles(value.translation, over: height), magnified: 1) }
        let pinch = MagnifyGesture().updating($magnification) { value, magnification, _ in magnification = value.magnification }
            .onEnded { value in held = moved(by: .zero, magnified: value.magnification) }
        return drag.simultaneously(with: pinch)
    }

    private func angles(_ translation: CGSize, over height: CGFloat) -> SIMD2<Double> { SIMD2(Double(translation.width), Double(translation.height)) * (.pi / Double(max(1, height))) }

    private func moved(by angles: SIMD2<Double>, magnified magnification: CGFloat) -> CameraPose? {
        pose?.orbited(by: angles, vertical: SIMD3(0, 1, 0)).dollied(by: 1 / max(magnification, 0.01))
    }

    private func request(filling size: CGSize) -> Request {
        let isMoving = turn != .zero || magnification != 1
        let framing: MaterialViewport.Framing =
            switch isMoving ? moved(by: turn, magnified: magnification) : held {
            case let pose? where views.count == 1: .pose(pose)
            case nil, .some: .views(views)
            }
        return Request(
            subject: subject, studio: studio.map(ObjectIdentifier.init), lighting: studio?.revision, form: form, framing: framing, meters: meters, width: Int((size.width * scale).rounded()),
            height: Int((size.height * scale).rounded()), quality: quality)
    }

    // --- [DRAWING]

    private func draw(_ request: Request) async {
        switch request.width > 0 && request.height > 0 {
        case false: return
        case true:
            do {
                try await viewport.draw([try await shape(for: request)], request.framing, by: studio, width: request.width, height: request.height, quality: request.quality) { @MainActor drawn in
                    (picture, failure) = (drawn, nil)
                }
            } catch {
                failure = error == .cancelled ? failure : (request, error)
            }
        }
    }

    private func shape(for request: Request) async throws(RenderingError) -> MaterialScene.Shape {
        let program = try await compiled.program(of: request.subject)
        let meters = request.meters ?? program.width
        width = meters
        return request.form.shape(of: .program(program, extent: SIMD2(repeating: meters)), spanning: meters)
    }

    private func surface(_ picture: MaterialViewport.Picture) -> some View {
        let program: MetalSurfaceProgram<MaterialViewport.Picture> = .passes(on: .sharedRunLoop()) { frame, drawing throws(RenderingError) in
            let color = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: drawing.frame.context.destination))
            return try ImagePresentation(blend: .disabled).passes(drawing.state.texture, into: frame.target, color: color)
        }
        return MetalSurface(MetalSurfaceContent(state: picture, program: program, cadence: .demand, device: picture.texture.device)).fallback { status in
            switch status {
            case .faulted(let error), .unavailable(let error): MaterialFailure(error: error)
            case .idle, .preparing, .active, .paused: EmptyView()
            }
        }.accessibilityLabel(Text("Rendered material", bundle: .module))
    }
}

struct MaterialFailure: View {
    @Environment(\.theme) private var theme
    let error: RenderingError
    var isBrief = false

    var body: some View {
        let description =
            switch error {
            case .refused(let refusal): refusal.description
            default: error.localizedDescription
            }
        switch isBrief {
        case true:
            Label { Text(verbatim: description).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }.padding(theme.spacing.sm).background(
                .regularMaterial, in: .rect(cornerRadius: theme.radii.control)
            ).padding(theme.spacing.sm)
        case false:
            ContentUnavailableView(LocalizedStringResource("Material preview unavailable", bundle: .module), systemImage: "exclamationmark.triangle", description: Text(verbatim: description))
        }
    }
}
