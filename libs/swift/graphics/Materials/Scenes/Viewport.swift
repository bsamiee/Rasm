internal import Concurrency
internal import Encoding
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import Synchronization
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public final class MaterialViewport: Sendable {
    public enum Framing: Equatable, Sendable {
        case views([material_view])
        case pose(CameraPose)
        case camera(Camera)

        public var count: Int {
            switch self {
            case .views(let views): views.count
            case .pose, .camera: 1
            }
        }

        fileprivate func shots(
            of scene: MaterialScene, over size: SIMD2<Int>, sampling: material_sampling, focus: imaging_lens_focus
        ) throws(RenderingError) -> (shots: [material_shot], pose: CameraPose?) {
            let aspect = Double(size.x / count) / Double(size.y)
            func shot(_ view: shading_camera_view) -> material_shot { material_shot(view: view, sampling: sampling, centered: 0, restarts: 0, focus: focus) }
            func single(_ camera: Camera) throws(RenderingError) -> [material_shot] { try [shot(camera.view(width: size.x, height: size.y))] }
            switch self {
            case .views(let views):
                let shots = views.map { view in shot(scene.shot(view, aspect: Float(aspect)).view) }
                return (shots, shots.count == 1 ? shots[0].view.camera.pose(around: scene.bounds.center) : nil)
            case .pose(let pose):
                let camera = try RenderingError.require(Camera(pose, aspect: aspect, holding: [scene.bounds]), or: .unmet(.parameters))
                return try (single(camera), pose)
            case .camera(let camera): return try (single(camera), nil)
            }
        }
    }

    @MemberwiseInit(.public) public struct Quality: Equatable, Sendable {
        public var moving: Int = 256
        public var resting: Int = 1024
        public var scale: Float = 1
        public var samples: UInt32 = UInt32(material_usual_settled)
        public var samplesPerFrame: UInt32 = 2
    }

    public struct Selection: Sendable {
        public let shot: Int
        public let identity: viewport_identity
        public let depthInMeters: Float?
    }

    public struct Picture: Equatable, Sendable {
        public let isFinished: Bool
        public let pose: CameraPose?
        fileprivate let canvas: Canvas
        fileprivate let shots: [material_shot]

        public var texture: any MTLTexture { canvas.picture.radiance }
        public var depths: (any MTLTexture)? { canvas.picture.depths }
        public var identities: (any MTLTexture)? { canvas.picture.identities }

        public static func == (one: Self, other: Self) -> Bool { one.canvas === other.canvas }

        @concurrent public func selection(at pixel: SIMD2<Int>, on ring: FrameRing? = nil) async throws(RenderingError) -> Selection? {
            try RenderingError.checkCancellation()
            try RenderingError.require(all(pixel .>= .zero) && all(pixel .< texture.extent), .region)
            switch (identities, depths) {
            case (nil, _), (_, nil): return nil
            case (let identities?, let depths?):
                let device = texture.device
                let frames =
                    switch ring {
                    case let ring?: ring
                    case nil: try Renderer.shared(for: device).offscreenRing()
                    }
                try RenderingError.require(frames.device === device, .sameDevice)
                let region = MTLRegionMake2D(pixel.x, pixel.y, 1, 1)
                let (pair, scalar) = (MemoryLayout<SIMD2<UInt32>>.stride, MemoryLayout<Float>.stride)
                let buffer = try device.buffer(of: UInt8.self, count: pair + scalar, options: .storageModeShared)
                let submission = try await frames.submit { graph throws(RenderingError) in
                    graph.retain(self)
                    try graph.encode([.copy(from: identities, region: region, to: buffer, bytesPerRow: pair), .copy(from: depths, region: region, to: buffer, offset: pair, bytesPerRow: scalar)])
                }
                _ = try await submission.completion()
                try RenderingError.checkCancellation()
                let shot = pixel.x / (texture.width / shots.count)
                let depth = shots[shot].view.depth
                return try unsafe buffer.withBytes { bytes in
                    let identity = viewport_identity_unpacked(bytes.load(fromByteOffset: 0, as: SIMD2<UInt32>.self))
                    let value = bytes.load(fromByteOffset: pair, as: Float.self)
                    let line = depth.offset.addingProduct(depth.scale, value)
                    let meters = depth.reciprocal == 0 ? line : 1 / line
                    return Selection(shot: shot, identity: identity, depthInMeters: value != depth.empty && meters > 0 && meters < 1e9 ? meters : nil)
                }
            }
        }
    }

    fileprivate final class Canvas: Sendable {
        let picture: MaterialScene.Picture

        init(on device: any MTLDevice, over size: SIMD2<Int>, identified: Bool) throws(RenderingError) {
            func plane(_ format: MTLPixelFormat, for usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws(RenderingError) -> any MTLTexture {
                try device.texture(.plane(format, over: size, usage: usage))
            }
            picture = try MaterialScene.Picture(
                radiance: plane(.rgba16Float, for: [.shaderRead, .shaderWrite, .renderTarget]), depths: identified ? plane(.r32Float) : nil, identities: identified ? plane(.rg32Uint) : nil)
        }
    }

    private struct Rested: Sendable { weak var program: MaterialProgram? }

    private struct Drawing: Sendable {
        let scene: MaterialScene
        let shots: [material_shot]
        let pose: CameraPose?
        let gathers: Bool
    }

    private struct Stage: Sendable {
        var scene: MaterialScene?
        var rested: [Rested] = []
        var previous: Canvas?
        private var canvases: [Canvas] = []

        mutating func canvas(on device: any MTLDevice, over size: SIMD2<Int>, identified: Bool) throws(RenderingError) -> Canvas {
            let first = canvases.first?.picture
            let compatible = first?.radiance.device === device && first?.radiance.extent == size && (first?.identities != nil) == identified
            canvases = compatible ? canvases : []
            switch canvases.indices.first(where: { index in isKnownUniquelyReferenced(&canvases[index]) }) {
            case let index?: return canvases[index]
            case nil:
                let next = try Canvas(on: device, over: size, identified: identified)
                canvases.append(next)
                return next
            }
        }

        mutating func settle(_ status: scheduling_status, into canvas: Canvas) {
            switch status {
            case .done, .cancelled: previous = canvas
            case .timed_out: self = Stage()
            default: break
            }
        }
    }

    private let owner: MaterialLibrary?
    private let current = Mutex<AtomicCell<UInt32>?>(nil)
    private let stage = Mutex(Stage())
    private let turns = AsyncLock()

    public init() { owner = nil }
    public init(in library: MaterialLibrary) { owner = library }

    @concurrent public func draw(
        _ shapes: @Sendable @autoclosure () async throws(RenderingError) -> [MaterialScene.Shape], _ framing: Framing = .views([.face]), through focus: imaging_lens_focus = imaging_lens_focus(),
        by studio: Studio? = nil, width: Int, height: Int, quality: Quality = Quality(), isIdentified: Bool = false, after previous: @Sendable @autoclosure () -> Picture? = nil,
        show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let invocation = AtomicCell<UInt32>(0)
        current.withLock { exchange(&$0, with: invocation) }?.cancel()
        let revision = studio?.revision
        func requireCurrent() throws(RenderingError) {
            try RenderingError.checkCancellation()
            try RenderingError.require(current.withLock { $0 === invocation } && studio?.revision == revision, .cancelled)
        }
        do throws(RenderingError) {
            try RenderingError.require(width > 0 && height > 0 && framing.count > 0 && width.isMultiple(of: framing.count), .parameters)
            var latest = previous()
            try requireCurrent()
            let stated = try await shapes()
            try requireCurrent()
            let programs = stated.lazy.flatMap(\.surfaces).compactMap(\.source)
            let size = SIMD2(width, height)
            let target = quality.samples == 0 ? UInt32(material_usual_settled) : quality.samples
            var first = true
            var ready: Drawing?

            func prepare(_ held: inout Stage) async throws(RenderingError) -> Drawing {
                let library = try RenderingError.require(owner ?? programs.first?.library ?? studio?.library ?? held.scene?.library, or: .unmet(.requiredInput))
                try studio?.library.require(library)
                let limit = try library.requiredDevice.maximumTexture2DExtent
                try RenderingError.require(size.max() <= limit, .capacity(size.max(), limit: limit))
                let standing = held.scene.flatMap { scene in scene.library === library ? scene : nil }
                let rested = !first || quality.moving == quality.resting || programs.isEmpty || standing != nil && held.rested.elementsEqual(programs) { saved, program in saved.program === program }
                let texels = rested ? quality.resting : quality.moving
                let scene: MaterialScene
                switch standing {
                case let standing?:
                    try await standing.edit(stated, texels: texels, until: invocation)
                    scene = standing
                case nil:
                    scene = try await MaterialScene(stated, in: library, texels: texels, until: invocation)
                    held.previous = nil
                }
                held.scene = scene
                held.rested = rested ? programs.map { Rested(program: $0) } : []
                try requireCurrent()
                let gathers = library.drawsScenes
                var sampling = material_sampling.quick
                (sampling.method, sampling.samples) = gathers ? (.denoised, quality.samplesPerFrame) : (.formed, 1)
                (sampling.scale, sampling.settled) = (quality.scale, target)
                let (shots, pose) = try framing.shots(of: scene, over: size, sampling: sampling, focus: focus)
                let drawing = Drawing(scene: scene, shots: shots, pose: pose, gathers: gathers)
                ready = rested ? drawing : nil
                return drawing
            }

            func drawn() async throws(RenderingError) -> Picture {
                try requireCurrent()
                var held = stage.withLock { exchange(&$0, with: Stage()) }
                defer { stage.withLock { $0 = held } }
                let drawing =
                    switch ready {
                    case let ready?: ready
                    case nil: try await prepare(&held)
                    }
                let scene = drawing.scene
                let canvas = try held.canvas(on: scene.library.requiredDevice, over: size, identified: isIdentified)
                var picture = canvas.picture
                picture.follows = held.previous?.picture.radiance
                return try await scene.withLighting(studio) { () async throws(RenderingError) in
                    try requireCurrent()
                    try await scene.draw(drawing.shots, by: studio, into: picture, pace: first ? .frame : .shared, until: invocation) { status in held.settle(status, into: canvas) }
                    first = false
                    let samples = try ready != nil && drawing.gathers ? scene.samples(in: picture.radiance) : target
                    return Picture(isFinished: ready != nil && samples >= target, pose: drawing.pose, canvas: canvas, shots: isIdentified ? drawing.shots : [])
                }
            }

            func advance() async throws(RenderingError) -> Bool {
                let next = try await turns.withLock(drawn)
                try requireCurrent()
                await show(next)
                extendLifetime(exchange(&latest, with: next))
                try requireCurrent()
                return !next.isFinished
            }
            while try await advance() {}
        } catch {
            try requireCurrent()
            throw error
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph { public mutating func retain(_ picture: MaterialViewport.Picture) { retain(object: picture.canvas) } }

extension shading_camera_pose {
    fileprivate func pose(around target: SIMD3<Double>) -> CameraPose? {
        func lanes(_ row: SIMD4<Float>) -> SIMD3<Double> { SIMD3<Double>(simd_make_float3(row)) }
        return CameraPose(eye: lanes(view_to_world.rows.3), target: target, up: lanes(view_to_world.rows.1), lens: CameraLens(lens))
    }
}
