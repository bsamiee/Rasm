internal import CoreGraphics
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Deblurring: ComputeEffect {
    public enum Blur: Sendable {
        case shake(EffectLength, toward: Angle = .zero)
        case lens(EffectLength, through: imaging_defocus = .portrait, closing: imaging_iris_closing = .init(), opening: (any MTLTexture)? = nil)
        case spread(any MTLTexture, version: UInt64? = nil)
    }

    @Init(label: "_") public var blur: Blur
    public var look: imaging_deconvolution = .standard

    private func records(over size: CGSize, in frame: EffectFrame) -> (restoring: imaging_deconvolution, lens: imaging_defocus?) {
        var restoring = look
        let pixel = Double(frame.context.pixelLength)
        switch blur {
        case .shake(let length, let way):
            let pixels = frame.points(length) / pixel
            (restoring.filter.width, restoring.filter.height) = (1, 1)
            restoring.shake = .init(x: Float(pixels * cos(way.radians)), y: Float(pixels * sin(way.radians)))
            return (restoring, nil)
        case .lens(let radius, let look, let closing, let opening):
            var lens = Defocus(.even(radius), look: look, closing: closing, opening: opening).record(over: size, in: frame)
            lens.time = 0
            let reach = abs(Double(lens.radius)) * Double(size.height) / pixel * Double(imaging_defocus_spread(lens.held.lens.pupil, lens.held.channel_scale))
            let side = 2 * UInt32(min(reach.rounded(.up), 4096)) + 1
            (restoring.filter.width, restoring.filter.height) = (side, side)
            return (restoring, lens)
        case .spread(let picture, _):
            (restoring.filter.width, restoring.filter.height) = (UInt32(clamping: picture.width), UInt32(clamping: picture.height))
            return (restoring, nil)
        }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let (restoring, lens) = records(over: frame.bounds.size, in: frame)
        return restoring.refusals + (lens?.refusals ?? [])
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let (stated, lens) = records(over: frame.context.size(of: source), in: frame)
        let restoring = stated.held
        let drawn = try lens.map { lens throws(RenderingError) in try spread(of: lens.held, across: Int(restoring.filter.width), over: source, session: textures.session, into: &graph) }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            switch blur {
            case .shake, .lens: [.plan(restoring.plan(of: input, blurredBy: drawn?.picture, version: drawn?.version, into: output))]
            case .spread(let picture, let version): [.plan(restoring.plan(of: input, blurredBy: picture, version: version, into: output))]
            }
        }
    }

    private func spread(
        of lens: imaging_defocus, across side: Int, over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (picture: any MTLTexture, version: UInt64?) {
        let opening: (any MTLTexture)? =
            switch blur {
            case .lens(_, _, _, let opening): opening
            case .shake, .spread: nil
            }
        let version = lens.version
        let sheet = try session.resources(of: Self.self, for: (version, side, opening.map { opening in ObjectIdentifier(opening) }), in: graph) { allocator throws(RenderingError) in
            PreparedTextures(try [allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Deblurring.Spread"), opening].compactMap(\.self))
        }
        let radius = lens.radius * Float(source.height)
        let shapes = imaging_defocus_shapes(radii: .init(x: radius, y: radius), first: .init(), last: .init(), columns: 1, rows: 1)
        try sheet.fill(in: &graph, label: "Deblurring.Spread", [.plan(lens.plan(of: shapes, through: opening, into: sheet.textures[0]))])
        return (sheet.textures[0], opening == nil ? version : nil)
    }
}
