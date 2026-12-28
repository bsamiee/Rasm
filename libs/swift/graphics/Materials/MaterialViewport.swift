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

    private enum Refinement: Sendable {
        case settling(Int)
        case gathering(samples: UInt32, Canvas)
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
    private let edits = AsyncLock()

    public init() {}

    // --- [DRAWING]

    @concurrent public func draw(
        _ shapes: [MaterialScene.Shape], _ framing: Framing = .views([.face]), by studio: Studio? = nil, width: Int, height: Int, quality: Quality = Quality(), isIdentified: Bool = false,
        show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        let programs = shapes.flatMap(\.surfaces).compactMap(\.source)
        let isRested = state.withLock(\.rested).elementsEqual(programs, by: ===)
        let opened = try await placed(shapes, texels: isRested ? quality.resting : quality.moving, in: studio?.library)
        func canvas(_ format: MTLPixelFormat) throws(RenderingError) -> Canvas { try self.canvas(format, on: opened.library.device, width: width, height: height) }
        let live = try canvas(.rgba16Float)
        let guides: (depths: Canvas, identities: Canvas)? = try isIdentified ? (canvas(.r32Float), canvas(.rg32Uint)) : nil
        let denoises = framing.isFlat && opened.library.supports(.denoised)
        let settles = denoises && quality.settling > 0

        func render(_ scene: MaterialScene, _ method: material_method, samples: UInt32, into canvas: Canvas, pace: scheduling_pace) async throws(RenderingError) {
            let shots = try framing.shots(of: scene, width: width, height: height).map { stated in
                var shot = stated
                (shot.sampling.method, shot.sampling.samples) = (method, samples)
                return shot
            }
            let picture = MaterialScene.Picture(radiance: canvas.texture, depths: guides?.depths.texture, identities: guides?.identities.texture)
            try await scene.render(shots, by: studio, into: picture, pace: pace)
        }
        func shown(_ canvas: Canvas, isFinished: Bool = false) async {
            await show(
                Picture(
                    texture: canvas.texture, depths: guides?.depths.texture, identities: guides?.identities.texture, isFinished: isFinished, number: state.withLock { held in held.counted() },
                    canvases: [canvas, guides?.depths, guides?.identities].compactMap(\.self)))
        }

        try await render(opened, denoises ? .denoised : .formed, samples: denoises ? 2 : 1, into: live, pace: scheduling_pace_frame)
        await shown(live, isFinished: isRested && !settles && quality.samples == 0)
        let scene = isRested ? opened : try await placed(shapes, texels: quality.resting, in: studio?.library)
        state.withLock { held in held.rested = programs }

        func next(after step: Refinement) async throws(RenderingError) -> Refinement? {
            switch step {
            case .settling(let frame) where denoises && frame < quality.settling:
                try await render(scene, .denoised, samples: 2, into: live, pace: scheduling_pace_frame)
                await shown(live, isFinished: quality.samples == 0 && frame == quality.settling - 1)
                return .settling(frame + 1)
            case .settling(0) where quality.samples == 0 && !isRested:
                try await render(scene, .formed, samples: 1, into: live, pace: scheduling_pace_frame)
                await shown(live, isFinished: true)
                return nil
            case .settling: return try quality.samples == 0 ? nil : .gathering(samples: 0, canvas(.rgba32Float))
            case .gathering(let samples, let gathered):
                try await render(scene, .traced, samples: 8, into: gathered, pace: scheduling_pace_shared)
                let isWhole = max(samples + 8, scene.samples(in: gathered.texture)) >= quality.samples
                switch isWhole || !denoises {
                case true: await shown(gathered, isFinished: isWhole)
                case false: ()
                }
                return isWhole ? nil : .gathering(samples: samples + 8, gathered)
            }
        }
        var step = Refinement.settling(0)
        while let following = try await next(after: step) { step = following }
    }

    private func placed(_ shapes: [MaterialScene.Shape], texels: Int, in library: MaterialLibrary?) async throws(RenderingError) -> MaterialScene {
        let sized = shapes.map { stated in
            var shape = stated
            shape.surfaces = stated.surfaces.map { surface in surface.baked(over: texels) }
            return shape
        }
        let owner = shapes.lazy.flatMap(\.surfaces).compactMap(\.source).first?.library ?? library
        return try await edits.withLock { () async throws(RenderingError) in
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
