public import CoreGraphics
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import ParametersLayout
public import Rendering
internal import ShadingLayout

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

extension EffectScene {
    var drivers: EffectDriver { sources.drivers }
    var authoredColors: [EffectColor] { sources.authoredColors }
    var readsContent: Bool { sources.readsContent }

    var environment: shading_light_environment {
        var environment = shading_light_environment()
        (environment.turn, environment.gain) = (surroundings?.turn ?? .zero, packed_float3(surroundings?.gain ?? .one))
        return environment
    }

    private var sources: [FieldPicture] { [depth, whole?.light, whole?.depth, surroundings?.radiance].compactMap(\.self) }

    func reads(in frame: EffectFrame) -> (depth: Bool, whole: Bool, wholeDepth: Bool, surroundings: Bool) {
        (depth: depth != nil, whole: whole != nil || frame.held != nil, wholeDepth: wholeDepth(in: frame) != nil, surroundings: surroundings != nil)
    }

    func views(of size: SIMD2<Int>, in frame: EffectFrame) throws(RenderingError) -> (seen: shading_camera_view, whole: shading_camera_view) {
        let part = frame.part
        switch (whole?.part, part) {
        case (nil, nil): return (try eye.view(width: size.x, height: size.y), shading_camera_view())
        case (let share, _):
            let share = share ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            let tile = part.map { part in SIMD2(Double(part.whole.x), Double(part.whole.y)) } ?? SIMD2<Double>(size)
            let first = part.map { part in SIMD2(Double(part.origin.x), Double(part.origin.y)) } ?? .zero
            let whole = tile / SIMD2(Double(share.size.width), Double(share.size.height))
            let corner = SIMD2<Float>(SIMD2(Double(share.minX), Double(share.minY)) * whole + first)
            try RenderingError.require(whole.isFinite && whole.min() >= 1 && whole.max() <= Double(Int32.max) && corner.isFinite, .parameters)
            let view = try eye.view(width: Int(whole.x.rounded()), height: Int(whole.y.rounded()))
            let width = try RenderingError.require(UInt32(exactly: size.x), or: .unmet(.parameters))
            let height = try RenderingError.require(UInt32(exactly: size.y), or: .unmet(.parameters))
            let seen = shading_camera_part(view, SIMD4(lowHalf: corner, highHalf: SIMD2<Float>(size)), width, height)
            try RenderingError.require(shading_camera_exists(seen.camera.lens), .parameters)
            return (seen, view)
        }
    }

    func pictures(
        beside light: (any MTLTexture)? = nil, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (depth: (any MTLTexture)?, whole: (any MTLTexture)?, wholeDepth: (any MTLTexture)?, surroundings: (any MTLTexture)?) {
        let kept = try surveyed(light, of: textures, in: frame, into: &graph)
        let linear = shading_color_pixel(space: .extendedLinearSRGB)
        return (
            depth: try graph.texture(laying: depth?.holding(.data), over: textures, in: frame),
            whole: try graph.leveled(graph.texture(of: whole?.light, as: linear, over: textures, in: frame) ?? kept),
            wholeDepth: try graph.texture(of: wholeDepth(in: frame)?.holding(.data), over: textures, in: frame),
            surroundings: try graph.texture(of: surroundings?.radiance, as: linear, over: textures, in: frame)
        )
    }

    private func wholeDepth(in frame: EffectFrame) -> FieldPicture? { whole == nil && frame.held != nil ? depth : whole?.depth }

    private func surveyed(_ light: (any MTLTexture)?, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        switch (whole, light, frame.survey) {
        case (nil, let light?, let survey?):
            let kept = try textures.standing(Self.self, [Surveyed.light: .rgba16Float], size: survey.small, in: graph)[.light]
            try graph.encode(survey.isTaken ? kept.map { kept throws(RenderingError) in try ImagePresentation.copy(light, into: kept) } ?? [] : [])
            return survey.isTaken ? nil : kept
        case (.some, _, _), (_, nil, _), (_, _, nil): return nil
        }
    }
}

extension EffectScene.Eye {
    fileprivate func view(width: Int, height: Int) throws(RenderingError) -> shading_camera_view {
        switch self {
        case .camera(let camera): return try camera.measured(from: .zero).view(width: width, height: height)
        case .photograph(let camera, let eyeHeight):
            var pose = try camera.parameters(width: width, height: height)
            pose.view_to_world.rows.3 = SIMD4(0, eyeHeight, 0, 1)
            return shading_camera_view(camera: pose, depth: shading_camera_depth(scale: 1, offset: 0, empty: 0, reciprocal: 0), jitter: .zero)
        case .panorama(let eyeHeight):
            var view = try Self.photograph(BackgroundCamera(direction: SIMD3(0, 0, -1)), height: eyeHeight).view(width: width, height: height)
            (view.camera.lens.kind, view.camera.lens.size) = (.equirectangular, SIMD2(2 * .pi, Float(CameraLens.panorama().height)))
            return view
        }
    }
}

struct BoundLamp {
    let record: shading_light
    var reaching: [any MTLResource] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    mutating func lit(_ lamps: [SceneLamp], within most: Int, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> [BoundLamp] {
        try lamps.surveyed(within: most) { lamp throws(RenderingError) in
            let bound = try lamp.binding(on: commandQueue.device) { picture, _ throws(RenderingError) in
                try opened(picture, as: shading_color_pixel(space: .extendedLinearSRGB), over: textures, in: frame)
            }
            return BoundLamp(record: bound.record, reaching: bound.reaching)
        }
    }
}

extension SceneLamp {
    var pictures: [FieldPicture] { [picture, profile?.holding(.data)].compactMap(\.self) + masks.compactMap(\.picture) }
    var refusals: [RenderingError.Refusal] { record.refusals + masks.flatMap(\.record.refusals) }
}

extension [SceneLamp] {
    var pictures: [FieldPicture] { flatMap(\.pictures) }
    var readsContent: Bool { pictures.readsContent }
    var refusals: [RenderingError.Refusal] { enumerated().flatMap { index, lamp in lamp.refusals.map { refusal in refusal.within("lamps[\(index)]") } } }

    func surveyed(within most: Int, binding bind: (SceneLamp) throws(RenderingError) -> BoundLamp = { BoundLamp(record: $0.record) }) throws(RenderingError) -> [BoundLamp] {
        try RenderingError.require(count: count, within: 0...most, at: "lamps")
        return try enumerated().map { index, lamp throws(RenderingError) in
            try lamp.requirePortable(at: "lamps[\(index)]")
            return try bind(lamp)
        }
    }
}
