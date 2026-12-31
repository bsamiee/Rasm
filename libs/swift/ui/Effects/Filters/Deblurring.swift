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

    private var picture: FieldPicture? {
        switch blur {
        case .shake, .corners: nil
        case .lens(_, _, let opening): opening
        case .spread(let picture, _, _): picture
        }
    }

    public var drivers: EffectDriver { picture?.drivers ?? [] }
    public var authoredColors: [EffectColor] { picture?.authoredColors ?? [] }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let (restoring, lens) = records(in: frame)
        return restoring.refusals + (lens?.refusals ?? [])
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let (record, lens) = records(in: frame, source: source)
        let restoring = record.held
        let spread: (picture: (any MTLTexture)?, version: UInt64?) =
            switch (blur, lens) {
            case (.lens(_, _, let opening), let lens?):
                try self.spread(
                    of: lens.held, through: graph.texture(of: opening, over: textures, in: frame), across: Int(restoring.filter.width), over: source, session: textures.session, into: &graph)
            case (.spread(let picture, let version, _), _): (try graph.texture(of: picture.holding(.data), over: textures, in: frame), version)
            case (.shake, _), (.corners, _), (.lens, nil): (nil, nil)
            }
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(restoring.plan(of: input, blurredBy: spread.picture, version: spread.version, into: output))] }
    }

    private func records(in frame: EffectFrame, source: (any MTLTexture)? = nil) -> (restoring: imaging_deconvolution, lens: imaging_defocus?) {
        var restoring = look
        let pitch = frame.pixelSize
        switch blur {
        case .shake(let length, let way, let turn):
            let points = frame.points(length)
            (restoring.filter.width, restoring.filter.height) = (1, 1)
            restoring.shake = .init(x: Float(points * cos(way.radians) / pitch.width), y: Float(points * sin(way.radians) / pitch.height))
            restoring.turn = Float(turn.radians)
            return (restoring, nil)
        case .corners(let deviation):
            restoring.corners = Float(frame.pixels(deviation))
            return (restoring, nil)
        case .lens(let radius, let look, let opening):
            var lens = Defocus(.even(radius), look: look, opening: opening).record(in: frame, source: source)
            lens.time = 0
            let height = frame.pixels(of: source).y
            let reach = abs(Double(lens.radius)) * Double(height) * Double(imaging_defocus_spread(lens.held.lens.pupil, lens.held.channel_scale))
            let side = UInt32(exactly: 2 * reach.rounded(.up) + 1) ?? .max
            (restoring.filter.width, restoring.filter.height) = (side, side)
            return (restoring, lens)
        case .spread(_, _, let areas):
            (restoring.columns, restoring.rows) = (areas.x, areas.y)
            return (restoring, nil)
        }
    }

    private func spread(
        of lens: imaging_defocus, through opening: (any MTLTexture)?, across side: Int, over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (picture: (any MTLTexture)?, version: UInt64?) {
        let radius = lens.radius * Float(source.height)
        let shapes = imaging_defocus_shapes(radii: .init(x: radius, y: radius), first: .init(), last: .init(), columns: 1, rows: 1)
        switch opening {
        case let opening?:
            let sheet = try graph.effectTexture(like: source, size: SIMD2(side, side), format: .rgba32Float, label: "Deblurring.Spread")
            try graph.encode(lens.plan(of: shapes, through: opening, into: sheet))
            return (sheet, nil)
        case nil:
            let sheet = try session.prepared(of: Self.self, for: .init(ComputeEffectSession.RecordKey(lens), side, source.height), into: &graph) { allocator throws(RenderingError) in
                try allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Deblurring.Spread")
            } filling: { sheet, _ throws(RenderingError) in
                [.plan(lens.plan(of: shapes, into: sheet))]
            }
            return (sheet.held, sheet.revision)
        }
    }
}
