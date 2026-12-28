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
    private struct Request: Equatable, Sendable {
        let program: ObjectIdentifier
        let studio: ObjectIdentifier?
        let views: material_view_flags
        let meters: Float
        let pixels: Int
    }

    private struct Picture: Equatable, Sendable {
        let texture: any MTLTexture

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.texture === rhs.texture }
    }

    @Environment(\.displayScale) private var scale
    @Environment(\.theme) private var theme
    @State private var displayed: (request: Request, result: Result<Picture, RenderingError>)?
    private let program: MaterialProgram
    private let studio: Studio?
    private let views: material_view_flags
    private let meters: Float
    private let maximum: Int

    public init(_ program: MaterialProgram, spanning meters: Float? = nil, views: material_view_flags = .whole, by studio: Studio? = nil, maximumPixels: Int? = nil) {
        self.program = program
        self.studio = studio
        self.views = views
        let width = meters ?? program.width
        self.meters = width.isFinite ? width : 0
        maximum = maximumPixels ?? Int.max
    }

    public var body: some View {
        let columns = CGFloat(max(1, views.rawValue.nonzeroBitCount))
        GeometryReader { geometry in
            let side = min(geometry.size.width / columns, geometry.size.height) * scale
            let pixels = min(maximum, Int(exactly: side.rounded(.up)) ?? 0)
            let request = Request(program: ObjectIdentifier(program), studio: studio.map(ObjectIdentifier.init), views: views, meters: meters, pixels: pixels)
            ZStack {
                switch displayed?.result {
                case .success(let picture): surface(picture)
                case .failure(let error): MaterialFailure(error: error)
                case nil: EmptyView()
                }
                switch displayed?.request == request {
                case false: ProgressView { Text("Rendering material", bundle: .module) }
                case true: EmptyView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: request) {
                switch displayed {
                case (let prior, .failure(let error))? where prior == request && error.refusesResubmission: return
                default: await draw(request)
                }
            }
        }.aspectRatio(columns, contentMode: .fit)
    }

    private func draw(_ request: Request) async {
        do { try await Task.sleep(for: .seconds(theme.motion.micro.duration)) } catch { return }
        let result = await Result { () async throws(RenderingError) in
            try RenderingError.require(request.meters > 0 && request.pixels > 0, .parameters)
            var sheet = material_sheet.quick
            sheet.views = request.views
            sheet.size = request.meters
            sheet.texels = min(sheet.texels, UInt32(clamping: request.pixels))
            sheet.cells = min(sheet.cells, sheet.texels)
            return Picture(texture: try await program.preview(sheet, by: studio, pixels: request.pixels))
        }
        switch Task.isCancelled {
        case true: return
        case false: displayed = (request, result)
        }
    }

    private func surface(_ picture: Picture) -> some View {
        let presentation: MetalSurfaceProgram<Picture> = .background(
            .passes { frame, picture, context, _ throws(RenderingError) in
                let color = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: .extendedLinearSRGB), to: metal_pixel_encoding(space: context.destination))
                return try ImagePresentation(blend: .disabled).passes(picture.texture, into: frame.target, color: color)
            })
        let content = MetalSurfaceContent(state: picture, program: presentation, cadence: .demand, device: picture.texture.device)
        return MetalSurface(content).fallback { status in
            switch status {
            case .faulted(let error), .unavailable(let error): MaterialFailure(error: error)
            case .idle, .preparing, .active, .paused: EmptyView()
            }
        }.accessibilityLabel(Text("Rendered material", bundle: .module))
    }
}

struct MaterialFailure: View {
    let error: RenderingError

    var body: some View {
        let description: Text =
            switch error {
            case .renderFailed(let failure?), .renderStalled(let failure): Text([failure.localizedFailureReason, failure.localizedDescription].compactMap(\.self).joined(separator: "\n"))
            default: Text(error.localizedDescription)
            }
        ContentUnavailableView(LocalizedStringResource("Material preview unavailable", bundle: .module), systemImage: "exclamationmark.triangle", description: description)
    }
}
