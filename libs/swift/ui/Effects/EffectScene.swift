public import CoreGraphics
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct EffectScene: Sendable {
    @TaggedCodable(tag: "kind") public enum Eye: Sendable {
        case camera(_ camera: Camera)
        case photograph(_ camera: BackgroundCamera = BackgroundCamera(), height: Float = 1.6)
        case panorama(height: Float = 1.6)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Whole: Sendable {
        public var light: FieldPicture
        public var depth: FieldPicture? = nil
        public var part: CGRect
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Surroundings: Sendable {
        public var radiance: FieldPicture
        public var turn: packed_quaternion = .zero
        public var gain: SIMD3<Float> = .one
    }

    private enum Surveyed { case light }

    public var eye: Eye = .photograph()
    public var depth: FieldPicture? = nil
    public var whole: Whole? = nil
    public var surroundings: Surroundings? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectScene {
    internal var drivers: EffectDriver { [depth, whole?.light, whole?.depth, surroundings?.radiance].compactMap(\.self).drivers }

    internal var readsContent: Bool { [depth, whole?.light, whole?.depth, surroundings?.radiance].contains { picture in picture?.source == .content } }

    internal func reads(in frame: EffectFrame) -> (depth: Bool, whole: Bool, wholeDepth: Bool, surroundings: Bool) {
        (depth: depth != nil, whole: whole != nil || frame.held != nil, wholeDepth: wholeDepth(in: frame) != nil, surroundings: surroundings != nil)
    }

    private func wholeDepth(in frame: EffectFrame) -> FieldPicture? { whole == nil && frame.held != nil ? depth : whole?.depth }

    internal func views(of size: SIMD2<Int>, in frame: EffectFrame) throws(RenderingError) -> (seen: shading_camera_view, whole: shading_camera_view) {
        let part = frame.part
        switch (whole?.part, part) {
        case (nil, nil): return (try eye.view(width: size.x, height: size.y), shading_camera_view())
        case (let share, _):
            let share = share ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            let tile = part.map { part in SIMD2(Double(part.whole.x), Double(part.whole.y)) } ?? SIMD2<Double>(size)
            let first = part.map { part in SIMD2(Double(part.origin.x), Double(part.origin.y)) } ?? .zero
            let whole = tile / SIMD2(Double(share.width), Double(share.height))
            try RenderingError.require(whole.min() > 0 && whole.max() <= Double(Int32.max), .parameters)
            let corner = SIMD2(Double(share.minX), Double(share.minY)) * whole + first
            let view = try eye.view(width: Int(whole.x.rounded()), height: Int(whole.y.rounded()))
            let seen = shading_camera_part(view, SIMD4(lowHalf: SIMD2<Float>(corner), highHalf: SIMD2<Float>(size)), UInt32(clamping: size.x), UInt32(clamping: size.y))
            return (seen, view)
        }
    }

    private func surveyed(
        _ light: (any MTLTexture)?, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        switch (whole, light, frame.survey) {
        case (nil, let light?, let survey?):
            let kept = try textures.standing(Self.self, [Surveyed.light: .rgba16Float], size: survey.small, in: graph)[.light]
            try graph.encode(survey.isTaken ? kept.map { kept throws(RenderingError) in try ImagePresentation.copy(light, into: kept) } ?? [] : [])
            return survey.isTaken ? nil : kept
        case (.some, _, _), (_, nil, _), (_, _, nil): return nil
        }
    }

    internal func pictures(
        beside light: (any MTLTexture)? = nil, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (depth: (any MTLTexture)?, whole: (any MTLTexture)?, wholeDepth: (any MTLTexture)?, surroundings: (any MTLTexture)?) {
        let kept = try surveyed(light, of: textures, in: frame, into: &graph)
        return (
            depth: try graph.texture(laying: depth?.holding(.data), over: textures, in: frame),
            whole: try textures.leveled(graph.texture(of: whole?.light, over: textures, in: frame) ?? kept, into: &graph),
            wholeDepth: try graph.texture(of: wholeDepth(in: frame)?.holding(.data), over: textures, in: frame), surroundings: try graph.texture(of: surroundings?.radiance, over: textures, in: frame)
        )
    }

    internal var environment: shading_light_environment {
        var environment = shading_light_environment()
        (environment.turn, environment.gain) = (surroundings?.turn ?? .zero, packed_float3(surroundings?.gain ?? .one))
        return environment
    }
}

extension EffectScene.Eye {
    fileprivate func view(width: Int, height: Int) throws(RenderingError) -> shading_camera_view {
        switch self {
        case .camera(let camera): return try camera.placed(width: width, height: height)
        case .photograph(let camera, let eyeHeight):
            var pose = camera.parameters(width: width, height: height)
            pose.view_to_world.rows.3 = SIMD4(0, eyeHeight, 0, 1)
            return shading_camera_view(camera: pose, depth: shading_camera_depth(scale: 1, offset: 0, empty: 0, reciprocal: 0), jitter: .zero)
        case .panorama(let eyeHeight):
            var pose = BackgroundCamera(direction: SIMD3(0, 0, -1)).parameters(width: width, height: height)
            pose.view_to_world.rows.3 = SIMD4(0, eyeHeight, 0, 1)
            (pose.lens.kind, pose.lens.size) = (.equirectangular, SIMD2(2 * .pi, .pi))
            return shading_camera_view(camera: pose, depth: shading_camera_depth(scale: 1, offset: 0, empty: 0, reciprocal: 0), jitter: .zero)
        }
    }
}

extension EffectTextures {
    internal func leveled(_ picture: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        switch picture {
        case let flat? where flat.textureType == .type2D && flat.mipmapLevelCount < MipPyramid.levelCount(width: flat.width, height: flat.height): try session.pyramid(of: flat, into: &graph)
        default: picture
        }
    }
}

extension Camera {
    internal func placed(width: Int, height: Int) throws(RenderingError) -> shading_camera_view {
        var view = try view(width: width, height: height)
        view.camera.view_to_world.rows.3 += SIMD4(SIMD3<Float>(origin), 0)
        return view
    }
}
