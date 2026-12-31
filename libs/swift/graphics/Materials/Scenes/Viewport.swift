internal import Concurrency
internal import Encoding
internal import Foundation
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public final class MaterialViewport: Sendable {
    public enum Framing: Equatable, Sendable {
        case views([material_view])
        case pose(CameraPose)
        case camera(Camera)

        fileprivate var count: Int {
            switch self {
            case .views(let views): views.count
            case .pose, .camera: 1
            }
        }

        fileprivate func shots(of scene: MaterialScene, width: Int, height: Int) throws(RenderingError) -> (shots: [material_shot], pose: CameraPose?) {
            let aspect = Double(width / count) / Double(height)
            func shots(by camera: Camera?) throws(RenderingError) -> [material_shot] {
                var shot = scene.shot(.face, aspect: Float(aspect))
                shot.view = try RenderingError.require(camera, or: .unmet(.parameters)).view(width: width, height: height)
                return [shot]
            }
            switch self {
            case .views(let views):
                let shots = views.map { view in scene.shot(view, aspect: Float(aspect)) }
                return (shots, shots.count == 1 ? shots[0].view.camera.pose(around: scene.bounds.center) : nil)
            case .pose(let pose): return try (shots(by: Camera(pose, aspect: aspect, holding: [scene.bounds])), pose)
            case .camera(let camera): return try (shots(by: camera), nil)
            }
        }
    }

    @MemberwiseInit(.public) public struct Quality: Equatable, Sendable {
        public var moving: Int = 256
        public var resting: Int = 1024
        public var scale: Float = 1
        public var samples: UInt32 = UInt32(material_usual_settled)
    }

    public struct Picture: Equatable, Sendable {
        public let isFinished: Bool
        package let pose: CameraPose?
        fileprivate let canvas: Canvas
        private let id = UUID()

        public var texture: any MTLTexture { canvas.picture.radiance }
        public var depths: (any MTLTexture)? { canvas.picture.depths }
        public var identities: (any MTLTexture)? { canvas.picture.identities }

        public static func == (one: Self, other: Self) -> Bool { one.id == other.id }
    }

    fileprivate final class Canvas: Sendable {
        struct Form: Equatable {
            let device: ObjectIdentifier
            let size: SIMD2<Int>
            let isIdentified: Bool
        }

        let form: Form
        let picture: MaterialScene.Picture

        init(_ form: Form, on device: any MTLDevice) throws(RenderingError) {
            func plane(_ format: MTLPixelFormat, for usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws(RenderingError) -> any MTLTexture {
                try device.texture(.plane(format, over: form.size, usage: usage))
            }
            self.form = form
            picture = try MaterialScene.Picture(
                radiance: plane(.rgba16Float, for: [.shaderRead, .shaderWrite, .renderTarget]), depths: form.isIdentified ? plane(.r32Float) : nil,
                identities: form.isIdentified ? plane(.rg32Uint) : nil)
        }
    }

    private struct Rested: Sendable { weak var program: MaterialProgram? }

    private struct Stage: Sendable {
        let scene: MaterialScene
        let rested: [Rested]
        var canvas: Canvas?
    }

    private struct State: Sendable {
        var invocation: AtomicCell<UInt32>?
        var stage: Stage?
        var canvases: [Canvas] = []

        mutating func settle(_ status: scheduling_status, into canvas: Canvas) {
            switch status {
            case .done, .cancelled: stage?.canvas = canvas
            case .timed_out:
                canvases.removeAll { held in held === canvas || held === stage?.canvas }
                stage = nil
            default: break
            }
        }

        mutating func available(_ form: Canvas.Form) -> Canvas? {
            canvases.removeAll { canvas in canvas.form != form }
            return canvases.indices.first { index in isKnownUniquelyReferenced(&canvases[index]) }.map { index in canvases[index] }
        }
    }

    private let state = Mutex(State())
    private let turns = AsyncLock()

    public init() {}

    @concurrent public func draw(
        _ shapes: @Sendable @autoclosure () async throws(RenderingError) -> [MaterialScene.Shape], _ framing: Framing = .views([.face]), through focus: imaging_lens_focus = imaging_lens_focus(),
        by studio: Studio? = nil, width: Int, height: Int, quality: Quality = Quality(), isIdentified: Bool = false, after previous: @Sendable @autoclosure () -> Picture? = nil,
        show: @Sendable (Picture) async -> Void
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let (invocation, revision) = (AtomicCell<UInt32>(0), studio?.revision)
        state.withLock { held in exchange(&held.invocation, with: invocation) }?.cancel()
        func requireCurrent() throws(RenderingError) {
            try RenderingError.checkCancellation()
            try RenderingError.require(state.withLock(\.invocation) === invocation && studio?.revision == revision, .cancelled)
        }
        do throws(RenderingError) {
            try RenderingError.require(width > 0 && height > 0 && framing.count > 0 && width.isMultiple(of: framing.count), .parameters)
            var (latest, isFirst) = (previous(), true)
            var rest: (scene: MaterialScene, shots: [material_shot], pose: CameraPose?)?
            try requireCurrent()
            let stated = try await shapes()
            try requireCurrent()
            let programs = stated.flatMap(\.surfaces).compactMap(\.source)
            let library = try RenderingError.require(programs.first?.library ?? studio?.library ?? state.withLock(\.stage)?.scene.library, or: .unmet(.requiredInput))
            let device = try library.requiredDevice
            try RenderingError.require(max(width, height) <= device.maximumTexture2DExtent, .capacity(max(width, height), limit: device.maximumTexture2DExtent))
            let form = Canvas.Form(device: ObjectIdentifier(device), size: SIMD2(width, height), isIdentified: isIdentified)
            let (gathers, target) = (library.drawsScenes, quality.samples == 0 ? Quality().samples : quality.samples)

            func allocate() throws(RenderingError) -> Canvas {
                let canvas = try Canvas(form, on: device)
                state.withLock { held in held.canvases.append(canvas) }
                return canvas
            }

            func scene(isRested: Bool) async throws(RenderingError) -> MaterialScene {
                let shapes = stated.map { shape in shape.formed(at: isRested ? quality.resting : quality.moving) }
                let standing = state.withLock(\.stage).flatMap { stage in stage.scene.library === library ? stage : nil }
                try await standing?.scene.edit(shapes)
                let scene =
                    switch standing {
                    case let standing?: standing.scene
                    case nil: try await MaterialScene(shapes, in: library)
                    }
                let stage = Stage(scene: scene, rested: isRested ? programs.map { program in Rested(program: program) } : [], canvas: standing?.canvas)
                extendLifetime(state.withLock { held in exchange(&held.stage, with: stage) })
                return scene
            }

            func drawn() async throws(RenderingError) -> Picture {
                try requireCurrent()
                let isRested = !isFirst || quality.moving == quality.resting || state.withLock(\.stage)?.rested.elementsEqual(programs) { held, program in held.program === program } == true
                let scene =
                    switch rest {
                    case let rest?: rest.scene
                    case nil: try await scene(isRested: isRested)
                    }
                return try await scene.withLighting(studio) { () async throws(RenderingError) in
                    try requireCurrent()
                    let (shots, pose): ([material_shot], CameraPose?) =
                        switch rest {
                        case let rest?: (rest.shots, rest.pose)
                        case nil: try framing.shots(of: scene, width: width, height: height)
                        }
                    let (follows, available) = state.withLock { held in (held.stage?.canvas, held.available(form)) }
                    let canvas =
                        switch available {
                        case let available?: available
                        case nil: try allocate()
                        }
                    var picture = canvas.picture
                    picture.follows = follows?.picture.radiance
                    let sampled = shots.map { stated in
                        var shot = stated
                        (shot.sampling.method, shot.sampling.samples) = gathers ? (.denoised, 2) : (.formed, 1)
                        (shot.sampling.scale, shot.sampling.settled, shot.focus, shot.restarts) = (quality.scale, target, focus, follows == nil ? 1 : 0)
                        return shot
                    }
                    try await scene.draw(sampled, by: studio, into: picture, pace: isFirst ? .frame : .shared, until: invocation) { status in
                        state.withLock { held in held.settle(status, into: canvas) }
                    }
                    (isFirst, rest) = (false, isRested ? (scene, shots, pose) : nil)
                    let samples = try isRested && gathers ? scene.samples(in: picture.radiance) : target
                    return Picture(isFinished: isRested && samples >= target, pose: pose, canvas: canvas)
                }
            }

            func advance() async throws(RenderingError) -> Bool {
                let next = try await turns.withLock { () async throws(RenderingError) in try await drawn() }
                extendLifetime(latest)
                latest = next
                try requireCurrent()
                await show(next)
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
