internal import CoreGraphics
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Blur: RenderedEffect {
    @TaggedCodable(tag: "kind") public enum Opening: Equatable, Sendable {
        case even(softness: Float = 0.42)
        case lens(_ pupil: imaging_lens_pupil, highlights: Float = 0)
        case picture(_ picture: FieldPicture, highlights: Float = 0)
    }

    public var radius: EffectLength = 12
    public var across: EffectLength? = nil
    public var angle: Angle = .zero
    public var opening: Opening = .even()
    public var steadiness: Float = 0
    public var edge: imaging_blur_edge = .normalize

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { opening.drawing?.drivers ?? [] }
    public var authoredColors: [EffectColor] { opening.drawing?.authoredColors ?? [] }

    private func record(in frame: EffectFrame, share: Double) -> imaging_blur {
        let radius = SIMD2(frame.points(radius), frame.points(across ?? radius)) * share
        let (opening, softness, pupil, highlights): (imaging_blur_opening, Float, imaging_lens_pupil, Float) =
            switch opening {
            case .even(let softness): (.even, softness, imaging_lens_pupil(), 0)
            case .lens(let pupil, let highlights): (.lens, 0.42, pupil.closed(), highlights)
            case .picture(_, let highlights): (.picture, 0.42, imaging_lens_pupil(), highlights)
            }
        return imaging_blur(
            radius: .init(x: Float(radius.x), y: Float(radius.y)), angle: Float(angle.radians), opening: opening, softness: softness, pupil: pupil, highlights: highlights, steadiness: steadiness,
            edge: edge)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = record(in: frame, share: 1)
        let (wide, narrow) = (abs(Double(record.radius.x)), abs(Double(record.radius.y)))
        let (along, across) = (cos(angle.radians), sin(angle.radians))
        let reach: CGSize =
            switch opening {
            case .even: CGSize(width: hypot(wide * along, narrow * across), height: hypot(wide * across, narrow * along))
            case .lens: .square(imaging_lens_reach(record.pupil) * Float(max(wide, narrow)))
            case .picture: CGSize(width: abs(wide * along) + abs(narrow * across), height: abs(wide * across) + abs(narrow * along))
            }
        var draw = EffectDraw(record, picture: opening.drawing, reach: edge.reach(reach, in: frame), spread: edge.spread(reach), dithers: true)
        let rows: @Sendable (Double) -> [EffectDraw] = { share in lines(in: frame, share: share) }
        draw.rows = imaging_blur_lines(record) == 0 ? nil : rows
        return draw
    }

    private func lines(in frame: EffectFrame, share: Double) -> [EffectDraw] {
        let record = record(in: frame, share: share)
        return (0..<imaging_blur_lines(record)).map { index in MotionBlur.draw(imaging_blur_line(record, index), in: frame) }
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.drawing(in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let opened = try graph.texture(of: opening.drawing, over: textures, in: frame)
            let work = imaging_blur_work(blur: record(in: frame, share: share.value).held, frame: imaging_blur_frame(frame, of: try textures.content()).held)
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(work.plan(of: input, share: share.picture, opening: opened, into: output))] }
        }
    }
}

extension Blur.Opening {
    fileprivate var drawing: FieldPicture? {
        switch self {
        case .even, .lens: nil
        case .picture(let picture, _): picture
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_blur_frame {
    init(_ frame: EffectFrame, of picture: any MTLTexture) {
        let format = picture.pixelFormat
        self.init(
            pixel: Float(frame.pixelSize.width), reads: UInt32(frame.reads()), primaries: frame.context.destination.stored(in: format).displayEncoding.primaries, exact: format == .rgba32Float ? 1 : 0)
    }
}

extension imaging_blur_edge {
    func reach(_ reach: CGSize, in frame: EffectFrame) -> CGSize {
        switch self {
        case .periodic, .mirror: CGSize(width: max(reach.width, frame.bounds.width), height: max(reach.height, frame.bounds.height))
        case .transparent, .clamp, .normalize, .layer: reach
        }
    }

    func spread(_ reach: CGSize) -> CGSize { self == .transparent ? reach : .zero }
}
