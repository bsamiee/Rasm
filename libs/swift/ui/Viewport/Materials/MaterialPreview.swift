internal import Effects
internal import Foundation
internal import Imaging
internal import Interface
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

    private struct Request: Equatable, Sendable {
        let program: ObjectIdentifier
        let studio: ObjectIdentifier?
        let lighting: UInt64?
        let form: Form
        let framing: MaterialViewport.Framing
        let meters: Float
        let width: Int
        let height: Int
        let quality: MaterialViewport.Quality
    }

    @Environment(\.displayScale) private var scale
    @State private var viewport = MaterialViewport()
    @State private var held: CameraPose?
    @State private var picture: MaterialViewport.Picture?
    @State private var failure: (request: Request, error: RenderingError)?
    @GestureState private var turn = SIMD2<Double>.zero
    @GestureState private var magnification: CGFloat = 1
    private let program: MaterialProgram
    private let form: Form
    private let views: [material_view]
    private let meters: Float
    private let studio: Studio?
    private let quality: MaterialViewport.Quality

    public init(
        _ program: MaterialProgram, as form: Form = .tile, spanning meters: Float? = nil, seen views: [material_view] = [.face], by studio: Studio? = nil,
        quality: MaterialViewport.Quality = MaterialViewport.Quality()
    ) {
        self.program = program
        self.form = form
        self.views = views
        self.meters = meters ?? program.width
        self.studio = studio
        self.quality = quality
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
        let reach = SIMD3(repeating: Double(meters) / 2)
        return held ?? CameraPose(eye: SIMD3(0, 0, 1), target: .zero, up: SIMD3(0, 1, 0))?.fitted(to: BoundingBox(minimum: -reach, maximum: reach), aspect: 1)
    }

    private func orbit(over height: CGFloat) -> some Gesture {
        let drag = DragGesture().updating($turn) { value, turn, _ in turn = angles(value.translation, over: height) }
            .onEnded { value in held = moved(by: angles(value.translation, over: height), magnified: 1) }
        let pinch = MagnifyGesture().updating($magnification) { value, magnification, _ in magnification = value.magnification }
            .onEnded { value in held = moved(by: .zero, magnified: value.magnification) }
        return drag.simultaneously(with: pinch)
    }

    private func angles(_ translation: CGSize, over height: CGFloat) -> SIMD2<Double> { SIMD2(translation.width, translation.height) / max(1, height) * .pi }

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
            program: ObjectIdentifier(program), studio: studio.map(ObjectIdentifier.init), lighting: studio?.revision, form: form, framing: framing, meters: meters, width: Int((size.width * scale).rounded()),
            height: Int((size.height * scale).rounded()), quality: quality)
    }

    // --- [DRAWING]

    private func draw(_ request: Request) async {
        switch request.width > 0 && request.height > 0 {
        case false: return
        case true:
            let shape = request.form.shape(of: .program(program, extent: SIMD2(repeating: request.meters)), spanning: request.meters)
            do {
                try await viewport.draw([shape], request.framing, by: studio, width: request.width, height: request.height, quality: request.quality) { @MainActor drawn in
                    (picture, failure) = (drawn, nil)
                }
            } catch {
                failure = error == .cancelled ? failure : (request, error)
            }
        }
    }

    private func surface(_ picture: MaterialViewport.Picture) -> some View {
        let program: MetalSurfaceProgram<MaterialViewport.Picture> = .background(
            .passes { frame, picture, context, _ throws(RenderingError) in
                let color = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: context.destination))
                return try ImagePresentation(blend: .disabled).passes(picture.texture, into: frame.target, color: color)
            })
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
