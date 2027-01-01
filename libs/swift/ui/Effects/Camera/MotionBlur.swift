internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct MotionBlur: RenderedEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Motion: Equatable, Sendable {
        @Init(label: "_") public var picture: FieldPicture
        public var field: shading_motion_field
        public var seconds: Float
        public var reach: EffectLength? = nil
        public var readout: SIMD2<Float> = .zero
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
    public var drivers: EffectDriver { (motion?.picture.drivers ?? []).union(dragged != 0 ? .drag : []) }
    public var authoredColors: [EffectColor] { motion?.picture.authoredColors ?? [] }

    private func record(in frame: EffectFrame) -> imaging_path_blur {
        let share = frame.share.value
        let velocity = frame.context.interaction.velocity
        let exposed = SIMD2(Double(velocity.dx), Double(velocity.dy)) * (dragged / 2)
        let stated = SIMD2(cos(angle.radians), sin(angle.radians)) * frame.points(travel)
        let along = SIMD2<Float>((stated + exposed) * share)
        let readout = (motion?.readout ?? .zero) * Float(share)
        return imaging_path_blur(
            travel: .init(x: along.x, y: along.y), center: .init(x: Float(center.x), y: Float(center.y)), zoom: Float(frame.points(zoom) * share), spin: Float(frame.points(spin) * share),
            order: order, roundness: roundness,
            shutter: imaging_shutter(seconds: Float(share) * (motion?.seconds ?? 0), opening: opening, closing: closing, phase: phase, readout: .init(x: readout.x, y: readout.y)),
            reach: motion?.reach.map { Float(frame.points($0)) } ?? .infinity, softness: softness, dispersion: dispersion, steadiness: steadiness, edge: edge)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw { Self.draw(record(in: frame), in: frame) }

    static func draw(_ record: imaging_path_blur, in frame: EffectFrame) -> EffectDraw {
        let farthest = 1 + 2 * abs(record.shutter.phase)
        let turned = hypot(record.zoom, record.spin)
        let reach = CGSize(width: CGFloat(farthest * (abs(record.travel.x) + turned)), height: CGFloat(farthest * (abs(record.travel.y) + turned)))
        return EffectDraw(record, reach: record.edge.reach(reach, in: frame), spread: record.edge.spread(reach), dithers: true, refusal: record.shutter.seconds > 0 ? .textureInputs : nil)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.drawing(in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let moved = try motion.map { motion throws(RenderingError) in try graph.motion(laying: motion.picture, by: motion.field, over: textures, in: frame) }
            let work = imaging_path_blur_work(blur: record(in: frame), motion: moved?.field ?? shading_motion_field(), frame: imaging_blur_frame(frame, of: try textures.content())).held
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(work.plan(of: input, share: share.picture, motion: moved?.picture, into: output))] }
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct CameraMotionBlur: ComputeEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Moved: Sendable {
        public var identifiers: FieldPicture
        public var objects: [reconstruction_object_motion]
    }

    public var depth: FieldPicture
    public var camera: Camera
    public var previous: Camera
    public var interval: Double = 1 / 24
    public var shutter: imaging_shutter = .cine
    public var light: ClosedRange<Float> = 0...1
    public var moved: Moved? = nil
    public var reach: EffectLength = .share(0.06)
    public var taps: UInt32 = 24
    public var discontinuity: Float = 0.01
    public var behind: FieldPicture? = nil
    public var seed: UInt32 = 0
    public var draw: UInt32 = 0

    private var inputs: [FieldPicture] { [depth, behind, moved?.identifiers].compactMap(\.self) }
    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { record(over: frame.bounds.size, in: frame).refusals }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let (blur, _, poses) = try traveled(in: frame)
        let reading: [imaging_motion_blur_role: Pass.Plan.Resource?] = [.scene: .expected, .motion: .expected, .depth: .expected, .behind: behind.map { _ in .expected }]
        return try blur.plan(size: frame.pixels, turning: poses, reading: reading).reach
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let identifiers = try graph.texture(laying: moved?.identifiers.holding(.data), sampling: .nearest, over: textures, in: frame)
        let seen: [imaging_motion_blur_role: any MTLTexture] = try graph.textures(of: [.depth: depth.holding(.data), .behind: behind], over: textures, in: frame)
        let part = frame.part
        let (blur, view, poses) = try traveled(in: frame, over: source)
        let shown = part.map { part in view.part(from: part.origin, size: source.extent) } ?? view
        let motion = try graph.effectTexture(like: source, format: .rgba16Float, label: "Camera.Motion")
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in
            let read = seen.merging([.motion: motion, .scene: input]) { _, own in own }
            let exposure = blur.plan(turning: poses, reading: .pictures(read), from: part?.origin ?? .init(), in: part?.whole ?? .init(), writing: [.picture: .texture(output)])
            return [
                .plan(try reconstruction_frame_history.live.plan(seeing: shown, reading: [.depth: seen[.depth], .identifiers: identifiers], moved: moved?.objects ?? [], writing: [.motion: motion])),
                .plan(exposure)
            ]
        }
    }

    private func record(behind lens: shading_camera_depth = .init(), over size: CGSize, in frame: EffectFrame) -> imaging_motion_blur {
        imaging_motion_blur(
            through: shutter, following: shading_motion_field_displacement(-Float(interval)), depth: lens, light: SIMD2(light.lowerBound, light.upperBound), discontinuity: discontinuity,
            reach: Float(frame.points(reach) / Double(min(size.width, size.height))), taps: taps, seed: shading_random_seed(seed: seed, draw: draw, stream: "camera-motion-blur"))
    }

    private func traveled(in frame: EffectFrame, over source: (any MTLTexture)? = nil) throws(RenderingError) -> (imaging_motion_blur, reconstruction_frame_motion, [packed_float4x4]) {
        try RenderingError.require(Float(interval).isNormal && interval > 0, .parameters)
        let view = try reconstruction_frame_motion(camera, after: previous, over: frame.pixels(of: source))
        let blur = record(behind: view.current.depth, over: source.map { frame.size(of: $0) } ?? frame.bounds.size, in: frame).held
        let (traveled, poses) = view.parted(over: blur.shutter, after: Float(interval), light: blur.light)
        return (blur, traveled, poses)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == MotionBlur {
    public static func dragBlur(exposure: Double = 0.5, taper: Float = 0.25) -> Self { Self(dragged: exposure, opening: taper, closing: taper) }

    public static func chromaticFringe(_ separation: EffectLength = 4, around center: UnitPoint = .center, order: Float = 2) -> Self {
        Self(zoom: separation, center: center, order: order, roundness: 0, dispersion: 1)
    }

    public static func spectralRainbow(_ travel: EffectLength = 10, angle: Angle = .zero) -> Self { Self(travel: travel, angle: angle, dispersion: 1) }
}
