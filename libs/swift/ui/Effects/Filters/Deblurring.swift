internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Deblurring: ComputeEffect {
    @TaggedCodable(tag: "kind") public enum Blur: Sendable {
        case shake(_ length: EffectLength, toward: Angle = .zero, turning: Angle = .zero)
        case lens(_ radius: EffectLength, through: imaging_defocus = .portrait, opening: FieldPicture? = nil)
        case corners(_ deviation: EffectLength)
        case spread(_ picture: FieldPicture, version: UInt64? = nil, areas: SIMD2<UInt32> = .zero)
    }

    @Init(label: "_") public var blur: Blur
    public var look: imaging_deconvolution = .standard

    public var drivers: EffectDriver {
        switch blur {
        case .shake, .corners: []
        case .lens(_, _, let opening): opening?.drivers ?? []
        case .spread(let picture, _, _): picture.drivers
        }
    }

    private func records(over size: CGSize, in frame: EffectFrame) -> (restoring: imaging_deconvolution, lens: imaging_defocus?) {
        var restoring = look
        let pixel = Double(frame.context.pixelLength)
        switch blur {
        case .shake(let length, let way, let turn):
            let pixels = frame.points(length) / pixel
            (restoring.filter.width, restoring.filter.height) = (1, 1)
            restoring.shake = .init(x: Float(pixels * cos(way.radians)), y: Float(pixels * sin(way.radians)))
            restoring.turn = Float(turn.radians)
            return (restoring, nil)
        case .corners(let deviation):
            restoring.corners = Float(frame.points(deviation) / pixel)
            return (restoring, nil)
        case .lens(let radius, let look, let opening):
            var lens = Defocus(.even(radius), look: look, opening: opening).record(over: size, in: frame)
            lens.time = 0
            let reach = abs(Double(lens.radius)) * Double(size.height) / pixel * Double(imaging_defocus_spread(lens.held.lens.pupil, lens.held.channel_scale))
            let side = UInt32(exactly: 2 * reach.rounded(.up) + 1) ?? .max
            (restoring.filter.width, restoring.filter.height) = (side, side)
            return (restoring, lens)
        case .spread(_, _, let areas):
            (restoring.columns, restoring.rows) = (areas.x, areas.y)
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
        let (record, lens) = records(over: frame.context.size(of: source), in: frame)
        let restoring = record.held
        let spread: (picture: (any MTLTexture)?, version: UInt64?) =
            switch (blur, lens) {
            case (.lens(_, _, let opening), let lens?):
                try self.spread(
                    of: lens.held, through: graph.texture(of: opening, over: textures, in: frame), across: Int(restoring.filter.width), over: source, session: textures.session, into: &graph)
            case (.spread(let picture, let version, _), _): (try graph.texture(of: picture.holding(.data), over: textures, in: frame), version)
            case (.shake, _), (.corners, _), (.lens, nil): (nil, nil)
            }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(restoring.plan(of: input, blurredBy: spread.picture, version: spread.version, into: output))]
        }
    }

    private func spread(
        of lens: imaging_defocus, through opening: (any MTLTexture)?, across side: Int, over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (picture: (any MTLTexture)?, version: UInt64?) {
        let version = lens.version
        let radius = lens.radius * Float(source.height)
        let shapes = imaging_defocus_shapes(radii: .init(x: radius, y: radius), first: .init(), last: .init(), columns: 1, rows: 1)
        let sheet = try session.prepared(of: Self.self, for: .init(version, side, opening.map { opening in ObjectIdentifier(opening) }), into: &graph) { allocator throws(RenderingError) in
            opening.map { opening in allocator.track(opening) }
            return try allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Deblurring.Spread")
        } filling: { sheet, _ throws(RenderingError) in
            [.plan(lens.plan(of: shapes, through: opening, into: sheet))]
        }
        return (sheet, opening == nil ? version : nil)
    }
}
