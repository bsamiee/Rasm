public import CoreGraphics
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FilterFunction: String, EffectFunction {
    case blur = "imaging_blur"
    case guided = "Imaging_guided"
    case tone = "Nearby_tone"
    case sharpen = "Adaptive_sharpen_parameters"
    case kuwahara = "imaging_kuwahara"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { self == .sharpen ? rawValue : nil }
    var usage: Shader.UsageType { .layerEffect }
    var dithersColor: Bool { true }
}

@MemberwiseInit(.public) public struct Blur: RenderedEffect {
    public enum Opening: Equatable, Sendable {
        case even(softness: Float = 0.42)
        case lens(Aperture, highlights: Float = 0)
        case picture(Image, highlights: Float = 0)
    }

    public var radius: EffectLength = 12
    public var across: EffectLength? = nil
    public var angle: Angle = .zero
    public var opening: Opening = .even()
    public var steadiness: Float = 0
    public var edge: imaging_blur_edge = .normalize

    public var appliesLimit: Bool { true }

    private func record(in frame: EffectFrame, share: Double = 1) -> imaging_blur {
        let radius = SIMD2(frame.points(radius), frame.points(across ?? radius)) * share
        let (opening, softness, pupil, highlights): (imaging_blur_opening, Float, Lens_pupil, Float) =
            switch opening {
            case .even(let softness): (.even, softness, Lens_pupil(), 0)
            case .lens(let aperture, let highlights): (.lens, 0.42, aperture.pupil, highlights)
            case .picture(_, let highlights): (.picture, 0.42, Lens_pupil(), highlights)
            }
        return imaging_blur(
            radius: .init(x: Float(radius.x), y: Float(radius.y)), angle: Float(angle.radians), opening: opening, softness: min(max(softness, 0.2), 16), pupil: pupil,
            highlights: min(max(highlights, 0), 16), steadiness: min(max(steadiness, 0), 1), edge: edge)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw { draw(record(in: frame), in: frame) }

    public func draws(in frame: EffectFrame) -> [EffectDraw] {
        let record = record(in: frame)
        let lines = imaging_blur_lines(record)
        return lines > 0 ? (0..<lines).map { index in MotionBlur.draw(imaging_blur_line(record, index), in: frame) } : [draw(record, in: frame)]
    }

    private func draw(_ record: imaging_blur, in frame: EffectFrame) -> EffectDraw {
        let (wide, narrow) = (abs(Double(record.radius.x)), abs(Double(record.radius.y)))
        let (along, across) = (cos(angle.radians), sin(angle.radians))
        let (image, reach): (Image?, CGSize) =
            switch opening {
            case .even: (nil, CGSize(width: hypot(wide * along, narrow * across), height: hypot(wide * across, narrow * along)))
            case .lens: (nil, .square(lens_reach(record.pupil) * Float(max(wide, narrow))))
            case .picture(let image, _): (image, CGSize(width: abs(wide * along) + abs(narrow * across), height: abs(wide * across) + abs(narrow * along)))
            }
        return EffectDraw(FilterFunction.blur, record, images: [image], reach: edge.reach(reach, in: frame), spread: edge.spread(reach))
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let work = imaging_blur_work(blur: record(in: frame, share: share.value), frame: imaging_blur_frame(frame, of: source))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(work.plan(of: input, share: share.picture, opening: textures.picture, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Blur {
    public static var blur: Self { Self() }
    public static func blur(radius: EffectLength) -> Self { Self(radius: radius) }
}

extension imaging_blur_frame {
    internal init(_ frame: EffectFrame, of picture: any MTLTexture) {
        let format = picture.pixelFormat
        self.init(
            pixel: Float(frame.context.pixelLength), reads: UInt32(frame.reads()), primaries: frame.context.destination.stored(in: format).displayEncoding.primaries,
            exact: format == .rgba32Float ? 1 : 0)
    }
}

extension imaging_blur_edge {
    internal func reach(_ reach: CGSize, in frame: EffectFrame) -> CGSize {
        switch self {
        case .periodic, .mirror: CGSize(width: max(reach.width, frame.bounds.width), height: max(reach.height, frame.bounds.height))
        case .transparent, .clamp, .normalize, .layer: reach
        }
    }

    internal func spread(_ reach: CGSize) -> CGSize { self == .transparent ? reach : .zero }
}
