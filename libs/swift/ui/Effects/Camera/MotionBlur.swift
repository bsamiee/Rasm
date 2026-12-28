public import CoreGraphics
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum CameraFunction: String, EffectFunction {
    case path = "imaging_path_blur"
    case defocus = "imaging_defocus_view"
    case star = "imaging_diffraction_view"
    case glare = "effect_glare"
    case shafts = "effect_shafts"
    case flare = "effect_flare"

    var name: String { "\(rawValue)_view" }
    var textureName: String? {
        switch self {
        case .path, .defocus, .star, .glare: nil
        case .shafts, .flare: rawValue
        }
    }
    var usage: Shader.UsageType { self == .flare ? .colorEffect : .layerEffect }
    var dithersColor: Bool { true }
}

@MemberwiseInit(.public) public struct MotionBlur: RenderedEffect {
    public struct Motion: Equatable, Sendable {
        public var field: motion_field
        public var seconds: Float
        public var reach: EffectLength?
        public var readout: SIMD2<Float>

        public init(_ field: motion_field, seconds: Float, reach: EffectLength? = nil, readout: SIMD2<Float> = .zero) {
            (self.field, self.seconds, self.reach, self.readout) = (field, seconds, reach, readout)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.field, rhs.field) && (lhs.seconds, lhs.reach, lhs.readout) == (rhs.seconds, rhs.reach, rhs.readout) }
    }

    public var travel: EffectLength = 0
    public var angle: Angle = .zero
    public var zoom: EffectLength = 0
    public var spin: EffectLength = 0
    public var center: UnitPoint = .center
    public var order: Float = 1
    public var roundness: Float = 1
    public var dragged: Double = 0
    public var motion: Motion? = nil
    public var opening: Float = 0
    public var closing: Float = 0
    public var phase: Float = 0
    public var softness: Float = 16
    public var dispersion: Float = 0
    public var steadiness: Float = 0
    public var edge: imaging_blur_edge = .clamp

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { dragged != 0 ? .drag : [] }

    private func record(in frame: EffectFrame, share: Double = 1) -> imaging_path_blur {
        let velocity = frame.context.interaction.velocity
        let exposed = SIMD2(Double(velocity.dx), Double(velocity.dy)) * (dragged / 2)
        let stated = SIMD2(cos(angle.radians), sin(angle.radians)) * frame.points(travel)
        let along = SIMD2<Float>((stated + exposed) * share)
        let readout = (motion?.readout ?? .zero) * Float(share)
        return imaging_path_blur(
            travel: .init(x: along.x, y: along.y), center: .init(x: Float(center.x), y: Float(center.y)), zoom: Float(frame.points(zoom) * share), spin: Float(frame.points(spin) * share),
            order: min(max(order, 0), 8), roundness: min(max(roundness, 0), 1),
            shutter: imaging_shutter(
                seconds: Float(share) * max(motion?.seconds ?? 0, 0), opening: min(max(opening, 0), 1), closing: min(max(closing, 0), 1), phase: min(max(phase, -0.5), 0.5),
                readout: .init(x: readout.x, y: readout.y)),
            reach: motion?.reach.map { Float(frame.points($0)) } ?? .infinity, softness: min(max(softness, 0.2), 16), dispersion: min(max(dispersion, 0), 1),
            steadiness: min(max(steadiness, 0), 1), edge: edge)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw { Self.draw(record(in: frame), in: frame) }

    internal static func draw(_ record: imaging_path_blur, in frame: EffectFrame) -> EffectDraw {
        let farthest = 1 + 2 * abs(record.shutter.phase)
        let turned = hypot(record.zoom, record.spin)
        let reach = CGSize(width: CGFloat(farthest * (abs(record.travel.x) + turned)), height: CGFloat(farthest * (abs(record.travel.y) + turned)))
        return EffectDraw(
            CameraFunction.path, record, reach: record.edge.reach(reach, in: frame), spread: record.edge.spread(reach), inlineFailure: record.shutter.seconds > 0 ? .textureInputs : nil)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let work = imaging_path_blur_work(blur: record(in: frame, share: share.value), motion: motion?.field ?? motion_field(), frame: imaging_blur_frame(frame, of: source))
        try RenderingError.require(motion == nil || textures.picture != nil, .requiredInput)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(work.plan(of: input, share: share.picture, motion: motion == nil ? nil : textures.picture, into: output))]
        }
    }
}

@MemberwiseInit(.public) public struct CameraMotionBlur: ComputeEffect {
    @MemberwiseInit(.public) public struct Moved: Sendable {
        public var identifiers: any MTLTexture
        public var objects: [Object_motion]
    }

    public var depth: any MTLTexture
    public var camera: Camera
    public var previous: Camera
    public var interval: Double = 1 / 24
    public var shutter: imaging_shutter = .cine
    public var moved: Moved? = nil
    public var reach: EffectLength = .share(0.06)
    public var taps: UInt32 = 24
    public var discontinuity: Float = 0.01
    public var behind: (any MTLTexture)? = nil
    public var draw: UInt32 = 0

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [depth, moved?.identifiers, behind].compactMap(\.self))
        try RenderingError.require(interval.isFinite && interval > 0, .parameters)
        let (view, poses) = try Frame_motion(camera, after: previous, covering: source).parted(over: shutter, after: Float(interval))
        let motion = try graph.effectTexture(like: source, format: .rgba16Float, label: "Camera.Motion")
        let record = imaging_motion_blur(
            through: shutter, following: motion_field_displacement(-Float(interval)), depth: view.current.depth, discontinuity: max(discontinuity, .ulpOfOne),
            reach: Float(frame.points(reach) / (Double(min(source.width, source.height)) * Double(frame.context.pixelLength))), taps: taps,
            seed: metal_seed_parameters(seed: 0, draw: draw, stream: 0))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            [
                .plan(Frame_history.live.plan(seeing: view, reading: [.depth: depth, .identifiers: moved?.identifiers], moved: moved?.objects ?? [], writing: [.motion: motion])),
                .plan(record.plan(of: input, turning: poses, reading: [.motion: motion, .depth: depth, .behind: behind], into: output))
            ]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == MotionBlur {
    public static func motionBlur(_ travel: EffectLength, angle: Angle = .zero) -> Self { Self(travel: travel, angle: angle) }
    public static func zoomBlur(_ zoom: EffectLength = 18, around center: UnitPoint = .center) -> Self { Self(zoom: zoom, center: center) }
    public static func spinBlur(_ spin: EffectLength = 18, around center: UnitPoint = .center) -> Self { Self(spin: spin, center: center) }
    public static func dragBlur(exposure: Double = 0.5, taper: Float = 0.25) -> Self { Self(dragged: exposure, opening: taper, closing: taper) }
    public static func chromaticFringe(_ separation: EffectLength = 4, around center: UnitPoint = .center, order: Float = 2) -> Self {
        Self(zoom: separation, center: center, order: order, roundness: 0, dispersion: 1)
    }
    public static func spectralRainbow(_ travel: EffectLength = 10, angle: Angle = .zero) -> Self { Self(travel: travel, angle: angle, dispersion: 1) }
}
