internal import AsyncAlgorithms
internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class MaterialViewport: Sendable {
    public enum Framing: Equatable, Sendable {
        case views([material_view])
        case pose(CameraPose)
        case camera(Camera)

        fileprivate var isFlat: Bool {
            switch self {
            case .views: true
            case .pose(let pose): pose.lens.isFlat
            case .camera(let camera): camera.clipFromScene != nil
            }
        }

        fileprivate func shots(of scene: MaterialScene, width: Int, height: Int) throws(RenderingError) -> [material_shot] {
            switch self {
            case .views(let views):
                let aspect = Float(width) / Float(max(1, views.count) * height)
                return views.map { view in scene.shot(view, aspect: aspect) }
            case .pose(let pose):
                switch Camera(pose, aspect: Double(width) / Double(height), holding: [scene.bounds]) {
                case let camera?: return try Self.camera(camera).shots(of: scene, width: width, height: height)
                case nil: throw .unmet(.parameters)
                }
            case .camera(let camera):
                var shot = scene.shot(.face, aspect: Float(width) / Float(height))
                shot.view = try camera.view(width: width, height: height)
                return [shot]
            }
        }
    }

    @MemberwiseInit(.public) public struct Quality: Equatable, Sendable {
        public var moving: Int = 256
        public var resting: Int = 1024
        public var settling: Int = 8
        public var samples: UInt32 = 256
    }

    public struct Picture: Equatable, Sendable {
        public let texture: any MTLTexture
        public let depths: (any MTLTexture)?
        public let identities: (any MTLTexture)?
        public let isFinished: Bool
        fileprivate let number: UInt64
        fileprivate let canvases: [Canvas]

        public static func == (one: Self, other: Self) -> Bool { one.texture === other.texture && one.number == other.number && one.isFinished == other.isFinished }
    }

    fileprivate final class Canvas: Sendable {
        let texture: any MTLTexture

        init(_ format: MTLPixelFormat, on device: any MTLDevice, width: Int, height: Int) throws(RenderingError) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = format == .rgba16Float ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            texture = try device.texture(descriptor)
        }

        func fits(_ device: any MTLDevice, _ width: Int, _ height: Int) -> Bool { texture.device === device && texture.width == width && texture.height == height }
    }

    private struct Drawing: Sendable {
        let shapes: [MaterialScene.Shape]
        let programs: [MaterialProgram]
        let framing: Framing
        let studio: Studio?
        let scene: MaterialScene
        let isRested: Bool
        let live: Canvas
        let guides: (depths: Canvas, identities: Canvas)?
        let opening: (method: material_method, samples: UInt32)
        let settling: Int

        func render(_ scene: MaterialScene, _ sampling: (method: material_method, samples: UInt32), into canvas: Canvas, pace: scheduling_pace) async throws(RenderingError) {
            let shots = try framing.shots(of: scene, width: canvas.texture.width, height: canvas.texture.height).map { stated in
                var shot = stated
                (shot.sampling.method, shot.sampling.samples) = sampling
                return shot
            }
            let picture = MaterialScene.Picture(radiance: canvas.texture, depths: guides?.depths.texture, identities: guides?.identities.texture)
            try await scene.render(shots, by: studio, into: picture, pace: pace)
        }
    }

    private struct State: Sendable {
        var scene: MaterialScene?
        var rested: [MaterialProgram] = []
        var canvases: [Canvas] = []
        var pictures: UInt64 = 0

        mutating func counted() -> UInt64 {
            pictures += 1
            return pictures
        }
    }

    private let state = Mutex(State())
    private let turns = AsyncLock()

    public init() {}

    // --- [DRAWING]

    @concurrent public func draw(
        _ shapes: @Sendable @autoclosure () async throws(RenderingError) -> [MaterialScene.Shape], _ framing: Framing = .views([.face]), by studio: Studio? = nil, width: Int, height: Int,
        quality: Quality = Quality(), isIdentified: Bool = false, show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        try await turns.withLock { () async throws(RenderingError) in
            let drawing = try await withTaskCancellationShield { () async throws(RenderingError) in
                let begun = try await opened(shapes(), framing, by: studio, width: width, height: height, quality: quality, isIdentified: isIdentified)
                try await begun.render(begun.scene, begun.opening, into: begun.live, pace: scheduling_pace_frame)
                await show(shown(begun.live, of: begun, isFinished: begun.isRested && begun.settling == 0 && quality.samples == 0))
                return begun
            }
            try RenderingError.checkCancellation()
            try await refine(drawing, quality: quality, show: show)
        }
    }

    private func opened(
        _ shapes: [MaterialScene.Shape], _ framing: Framing, by studio: Studio?, width: Int, height: Int, quality: Quality, isIdentified: Bool
    ) async throws(RenderingError) -> Drawing {
        let programs = shapes.flatMap(\.surfaces).compactMap(\.source)
        let isRested = state.withLock(\.rested).elementsEqual(programs, by: ===)
        let scene = try await placed(shapes, texels: isRested ? quality.resting : quality.moving, in: studio?.library)
        func canvas(_ format: MTLPixelFormat) throws(RenderingError) -> Canvas { try self.canvas(format, on: scene.library.device, width: width, height: height) }
        let denoises = framing.isFlat && scene.library.supports(.denoised)
        return try Drawing(
            shapes: shapes, programs: programs, framing: framing, studio: studio, scene: scene, isRested: isRested, live: canvas(.rgba16Float),
            guides: isIdentified ? (canvas(.r32Float), canvas(.rg32Uint)) : nil, opening: denoises ? (.denoised, 2) : (.formed, 1), settling: denoises ? quality.settling : 0)
    }

    private func refine(_ drawing: Drawing, quality: Quality, show: @Sendable (Picture) async -> Void) async throws(RenderingError) {
        let scene = drawing.isRested ? drawing.scene : try await placed(drawing.shapes, texels: quality.resting, in: drawing.studio?.library)
        state.withLock { held in held.rested = drawing.programs }
        let frames = max(drawing.settling, drawing.isRested || quality.samples > 0 ? 0 : 1)
        try await (0..<frames).async.forEach { frame async throws(RenderingError) in
            try await drawing.render(scene, drawing.opening, into: drawing.live, pace: scheduling_pace_frame)
            await show(shown(drawing.live, of: drawing, isFinished: quality.samples == 0 && frame == frames - 1))
        }
        switch quality.samples {
        case 0: ()
        case let samples:
            let gathered = try canvas(.rgba32Float, on: scene.library.device, width: drawing.live.texture.width, height: drawing.live.texture.height)
            try await stride(from: 0, to: samples, by: 8).async.prefix { _ in scene.samples(in: gathered.texture) < samples }.forEach { _ async throws(RenderingError) in
                try await drawing.render(scene, (.traced, 8), into: gathered, pace: scheduling_pace_shared)
                switch drawing.settling {
                case 0: await show(shown(gathered, of: drawing))
                case _: ()
                }
            }
            await show(shown(gathered, of: drawing, isFinished: true))
        }
    }

    private func shown(_ canvas: Canvas, of drawing: Drawing, isFinished: Bool = false) -> Picture {
        Picture(
            texture: canvas.texture, depths: drawing.guides?.depths.texture, identities: drawing.guides?.identities.texture, isFinished: isFinished, number: state.withLock { held in held.counted() },
            canvases: [canvas, drawing.guides?.depths, drawing.guides?.identities].compactMap(\.self))
    }

    private func placed(_ shapes: [MaterialScene.Shape], texels: Int, in library: MaterialLibrary?) async throws(RenderingError) -> MaterialScene {
        let sized = shapes.map { stated in
            var shape = stated
            shape.surfaces = stated.surfaces.map { surface in surface.baked(over: texels) }
            return shape
        }
        let owner = shapes.lazy.flatMap(\.surfaces).compactMap(\.source).first?.library ?? library
        switch state.withLock(\.scene) {
        case let scene? where owner == nil || owner === scene.library:
            try await scene.edit(sized)
            return scene
        case nil, .some:
            let scene = try await MaterialScene(sized, in: owner)
            state.withLock { held in held.scene = scene }
            return scene
        }
    }

    private func canvas(_ format: MTLPixelFormat, on device: any MTLDevice, width: Int, height: Int) throws(RenderingError) -> Canvas {
        let free = state.withLock { held -> Canvas? in
            held.canvases.removeAll { canvas in !canvas.fits(device, width, height) }
            return held.canvases.indices.first { index in held.canvases[index].texture.pixelFormat == format && isKnownUniquelyReferenced(&held.canvases[index]) }.map { index in held.canvases[index] }
        }
        switch free {
        case let canvas?: return canvas
        case nil:
            let made = try Canvas(format, on: device, width: width, height: height)
            state.withLock { held in held.canvases.append(made) }
            return made
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialSurface {
    fileprivate var source: MaterialProgram? {
        switch self {
        case .program(let program, _, _, _, _, _): program
        case .uniform, .baked: nil
        }
    }

    fileprivate func baked(over texels: Int) -> Self {
        switch self {
        case .program(let program, let extent, let corner, _, let environment, let instance):
            .program(program, extent: extent, corner: corner, texels: texels, environment: environment, instance: instance)
        case .uniform, .baked: self
        }
    }
}
