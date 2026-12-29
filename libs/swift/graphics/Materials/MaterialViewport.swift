internal import Concurrency
public import ImagingLayout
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
        public var scale: Float = 1
        public var samples: UInt32 = 256
    }

    public struct Picture: Equatable, Sendable {
        public var texture: any MTLTexture { canvas.picture.radiance }
        public var depths: (any MTLTexture)? { canvas.picture.depths }
        public var identities: (any MTLTexture)? { canvas.picture.identities }
        public let isFinished: Bool
        fileprivate let number: UInt64
        fileprivate let canvas: Canvas

        public static func == (one: Self, other: Self) -> Bool { one.texture === other.texture && one.number == other.number && one.isFinished == other.isFinished }
    }

    fileprivate final class Canvas: Sendable {
        let picture: MaterialScene.Picture

        init(on device: any MTLDevice, width: Int, height: Int, isIdentified: Bool) throws(RenderingError) {
            func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                descriptor.usage = format == .rgba16Float ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
                descriptor.storageMode = .private
                return try device.texture(descriptor)
            }
            picture = try MaterialScene.Picture(radiance: plane(.rgba16Float), depths: isIdentified ? plane(.r32Float) : nil, identities: isIdentified ? plane(.rg32Uint) : nil)
        }
    }

    private struct Drawing: Sendable {
        let scene: MaterialScene
        let shots: [material_shot]
        let samples: UInt32
    }

    private struct State: Sendable {
        var scene: MaterialScene?
        var rested: [MaterialProgram] = []
        var canvases: [Canvas] = []
        var last: (any MTLTexture)?
        var pictures: UInt64 = 0
    }

    private let state = Mutex(State())
    private let turns = AsyncLock()

    public init() {}

    // --- [DRAWING]

    @concurrent public func draw(
        _ shapes: @Sendable @autoclosure () async throws(RenderingError) -> [MaterialScene.Shape], _ framing: Framing = .views([.face]), through focus: imaging_lens_focus = imaging_lens_focus(),
        by studio: Studio? = nil, width: Int, height: Int, quality: Quality = Quality(), isIdentified: Bool = false, after previous: @Sendable @autoclosure () -> Picture? = nil,
        show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        func prepared(_ shapes: [MaterialScene.Shape], _ programs: [MaterialProgram], at texels: Int) async throws(RenderingError) -> Drawing {
            let scene = try await placed(shapes, texels: UInt32(clamping: texels), in: programs.first?.library ?? studio?.library)
            let gathers = scene.library.drawsScenes
            let shots = try framing.shots(of: scene, width: width, height: height).map { stated in
                var shot = stated
                (shot.sampling.method, shot.sampling.samples) = gathers ? (.denoised, 2) : (.formed, 1)
                (shot.sampling.scale, shot.sampling.settled, shot.focus) = (quality.scale, quality.samples, focus)
                return shot
            }
            return Drawing(scene: scene, shots: shots, samples: gathers ? quality.samples : 0)
        }
        func present(_ drawing: Drawing, isRested: Bool, pace: scheduling_pace) async throws(RenderingError) -> Bool {
            let live = try canvas(on: drawing.scene.library.device, width: width, height: height, isIdentified: isIdentified)
            var picture = live.picture
            picture.follows = state.withLock(\.last)
            try await drawing.scene.render(drawing.shots, by: studio, into: picture, pace: pace)
            let finished = isRested && (drawing.samples == 0 || drawing.scene.samples(in: picture.radiance) >= drawing.samples)
            let number = state.withLock { held in
                held.last = picture.radiance
                held.pictures += 1
                return held.pictures
            }
            await show(Picture(isFinished: finished, number: number, canvas: live))
            return finished
        }
        try await turns.withLock { () async throws(RenderingError) in
            let (stated, programs, ready, finished) = try await withTaskCancellationShield { () async throws(RenderingError) in
                let prior = previous()?.texture
                let stated = try await shapes()
                let programs = Array(stated.lazy.flatMap(\.surfaces).compactMap(\.source))
                let isRested = state.withLock { held in
                    held.last = prior ?? held.last
                    return quality.moving == quality.resting || held.rested.elementsEqual(programs, by: ===)
                }
                let drawing = try await prepared(stated, programs, at: isRested ? quality.resting : quality.moving)
                let finished = try await present(drawing, isRested: isRested, pace: .frame)
                return (stated, programs, isRested ? drawing : nil, finished)
            }
            try RenderingError.checkCancellation()
            let drawing =
                switch ready {
                case let drawing?: drawing
                case nil: try await prepared(stated, programs, at: quality.resting)
                }
            state.withLock { held in held.rested = programs }
            while !finished, try await !present(drawing, isRested: true, pace: .shared) {}
        }
    }

    private func placed(_ shapes: [MaterialScene.Shape], texels: UInt32, in owner: MaterialLibrary?) async throws(RenderingError) -> MaterialScene {
        let sized = shapes.map { stated in
            var shape = stated
            shape.surfaceTexels = texels
            return shape
        }
        switch state.withLock(\.scene) {
        case let scene? where owner == nil || owner === scene.library:
            try await scene.edit(sized)
            return scene
        case nil, .some:
            let scene = try await MaterialScene(sized, in: owner)
            state.withLock { held in (held.scene, held.last) = (scene, nil) }
            return scene
        }
    }

    private func canvas(on device: any MTLDevice, width: Int, height: Int, isIdentified: Bool) throws(RenderingError) -> Canvas {
        let free = state.withLock { held -> Canvas? in
            held.canvases.removeAll { canvas in
                let texture = canvas.picture.radiance
                return texture.device !== device || texture.width != width || texture.height != height || (canvas.picture.identities != nil) != isIdentified
            }
            return held.canvases.indices.first { index in isKnownUniquelyReferenced(&held.canvases[index]) }.map { index in held.canvases[index] }
        }
        switch free {
        case let canvas?: return canvas
        case nil:
            let made = try Canvas(on: device, width: width, height: height, isIdentified: isIdentified)
            state.withLock { held in held.canvases.append(made) }
            return made
        }
    }
}
