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

        fileprivate func shots(of scene: MaterialScene, width: Int, height: Int) throws(RenderingError) -> [material_shot] {
            switch self {
            case .views(let views):
                let aspect = Float(width) / Float(max(1, views.count) * height)
                return views.map { view in scene.shot(view, aspect: aspect) }
            case .pose(let pose):
                var shot = scene.shot(.face, aspect: Float(width) / Float(height))
                switch Camera(pose, aspect: Double(width) / Double(height), holding: [scene.bounds]) {
                case let camera?: shot.view = try camera.view(width: width, height: height)
                case nil: throw .unmet(.parameters)
                }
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
        public let isFinished: Bool
        fileprivate let number: UInt64

        public static func == (one: Self, other: Self) -> Bool { one.texture === other.texture && one.number == other.number && one.isFinished == other.isFinished }
    }

    private enum Refinement: Sendable {
        case settling(Int)
        case gathering(samples: UInt32)
    }

    private struct Targets: Sendable {
        let live: any MTLTexture
        let gathered: any MTLTexture

        init(on device: any MTLDevice, width: Int, height: Int) throws(RenderingError) {
            func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                descriptor.usage = usage
                descriptor.storageMode = .private
                return try device.texture(descriptor)
            }
            live = try texture(.rgba16Float, [.shaderRead, .shaderWrite, .renderTarget])
            gathered = try texture(.rgba32Float, [.shaderRead, .shaderWrite])
        }

        func fits(_ device: any MTLDevice, _ width: Int, _ height: Int) -> Bool { live.device === device && live.width == width && live.height == height }
    }

    private struct State: Sendable {
        var scene: MaterialScene?
        var rested: [MaterialProgram] = []
        var targets: Targets?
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
        _ shapes: [MaterialScene.Shape], _ framing: Framing = .views([.face]), by studio: Studio? = nil, width: Int, height: Int, quality: Quality = Quality(),
        show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        let programs = shapes.flatMap(\.surfaces).compactMap(\.source)
        let isRested = state.withLock(\.rested).elementsEqual(programs, by: ===)
        let opened = try await placed(shapes, texels: isRested ? quality.resting : quality.moving)
        let targets = try targets(on: opened.library.device, width: width, height: height)
        let denoises = opened.library.supports(.denoised)
        let settles = denoises && quality.settling > 0

        func render(_ scene: MaterialScene, _ method: material_method, samples: UInt32, into texture: any MTLTexture, pace: scheduling_pace) async throws(RenderingError) {
            let shots = try framing.shots(of: scene, width: width, height: height).map { stated in
                var shot = stated
                (shot.sampling.method, shot.sampling.samples) = (method, samples)
                return shot
            }
            try await scene.render(shots, by: studio, into: MaterialScene.Picture(radiance: texture), pace: pace)
        }
        func shown(_ texture: any MTLTexture, isFinished: Bool = false) async { await show(Picture(texture: texture, isFinished: isFinished, number: state.withLock { held in held.counted() })) }

        let opening: (method: material_method, samples: UInt32, texture: any MTLTexture) = (denoises ? .denoised : .formed, denoises ? 2 : 1, targets.live)
        try await render(opened, opening.method, samples: opening.samples, into: opening.texture, pace: scheduling_pace_frame)
        await shown(opening.texture, isFinished: isRested && !settles && quality.samples == 0)
        let scene = isRested ? opened : try await placed(shapes, texels: quality.resting)
        state.withLock { held in held.rested = programs }

        func next(after step: Refinement) async throws(RenderingError) -> Refinement? {
            switch step {
            case .settling(let frame) where denoises && frame < quality.settling:
                try await render(scene, .denoised, samples: 2, into: targets.live, pace: scheduling_pace_frame)
                await shown(targets.live, isFinished: quality.samples == 0 && frame == quality.settling - 1)
                return .settling(frame + 1)
            case .settling(0) where quality.samples == 0 && !isRested:
                try await render(scene, .formed, samples: 1, into: targets.live, pace: scheduling_pace_frame)
                await shown(targets.live, isFinished: true)
                return nil
            case .settling: return quality.samples == 0 ? nil : .gathering(samples: 0)
            case .gathering(let samples):
                try await render(scene, .traced, samples: 8, into: targets.gathered, pace: scheduling_pace_shared)
                let isWhole = max(samples + 8, scene.samples(in: targets.gathered)) >= quality.samples
                switch isWhole || !denoises {
                case true: await shown(targets.gathered, isFinished: isWhole)
                case false: ()
                }
                return isWhole ? nil : .gathering(samples: samples + 8)
            }
        }
        var step = Refinement.settling(0)
        while let following = try await next(after: step) { step = following }
    }

    private func placed(_ shapes: [MaterialScene.Shape], texels: Int) async throws(RenderingError) -> MaterialScene {
        let sized = shapes.map { stated in
            var shape = stated
            shape.surfaces = stated.surfaces.map { surface in surface.baked(over: texels) }
            return shape
        }
        let owner = shapes.lazy.flatMap(\.surfaces).compactMap(\.source).first?.library
        return try await edits.withLock { () async throws(RenderingError) in
            switch state.withLock(\.scene) {
            case let scene? where owner == nil || owner === scene.library:
                try await scene.edit(sized)
                return scene
            case nil, .some:
                let scene = try await MaterialScene(sized)
                state.withLock { held in held.scene = scene }
                return scene
            }
        }
    }

    private func targets(on device: any MTLDevice, width: Int, height: Int) throws(RenderingError) -> Targets {
        switch state.withLock(\.targets) {
        case let held? where held.fits(device, width, height): return held
        case nil, .some:
            let made = try Targets(on: device, width: width, height: height)
            state.withLock { held in held.targets = made }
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
