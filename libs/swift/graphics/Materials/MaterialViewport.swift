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
        let focus: imaging_lens_focus
        let studio: Studio?
        let width: Int
        let height: Int
        let quality: Quality
        let isIdentified: Bool
    }

    private struct State: Sendable {
        var scene: MaterialScene?
        var rested: [MaterialProgram] = []
        var canvases: [Canvas] = []
        var last: (any MTLTexture)?
        var isFinished = false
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
        try await turns.withLock { () async throws(RenderingError) in
            let drawing = try await withTaskCancellationShield { () async throws(RenderingError) in
                state.withLock { held in held.last = previous()?.texture ?? held.last }
                let shapes = try await shapes()
                let drawing = Drawing(
                    shapes: shapes, programs: shapes.flatMap(\.surfaces).compactMap(\.source), framing: framing, focus: focus, studio: studio, width: width, height: height, quality: quality,
                    isIdentified: isIdentified)
                let isRested = state.withLock(\.rested).elementsEqual(drawing.programs, by: ===)
                let scene = try await placed(shapes, texels: isRested ? quality.resting : quality.moving, in: studio?.library)
                try await show(drawn(drawing, in: scene, isRested: isRested, pace: scheduling_pace.frame))
                return drawing
            }
            try RenderingError.checkCancellation()
            let scene = try await placed(drawing.shapes, texels: quality.resting, in: studio?.library)
            state.withLock { held in held.rested = drawing.programs }
            let pictures = ThrowingStream(unfolding: { [self] () async throws(RenderingError) -> Picture? in
                state.withLock(\.isFinished) ? nil : try await drawn(drawing, in: scene, isRested: true, pace: scheduling_pace.shared)
            })
            try await pictures.forEach { picture in await show(picture) }
        }
    }

    private func drawn(_ drawing: Drawing, in scene: MaterialScene, isRested: Bool, pace: scheduling_pace) async throws(RenderingError) -> Picture {
        func canvas(_ format: MTLPixelFormat) throws(RenderingError) -> Canvas { try self.canvas(format, on: scene.library.device, width: drawing.width, height: drawing.height) }
        let gathers = scene.library.drawsScenes
        let (live, depths, identities) = try (canvas(.rgba16Float), drawing.isIdentified ? canvas(.r32Float) : nil, drawing.isIdentified ? canvas(.rg32Uint) : nil)
        let shots = try drawing.framing.shots(of: scene, width: drawing.width, height: drawing.height).map { stated in
            var shot = stated
            (shot.sampling.method, shot.sampling.samples) = gathers ? (.denoised, 2) : (.formed, 1)
            (shot.sampling.scale, shot.sampling.settled, shot.focus) = (drawing.quality.scale, drawing.quality.samples, drawing.focus)
            return shot
        }
        let picture = MaterialScene.Picture(radiance: live.texture, depths: depths?.texture, identities: identities?.texture, follows: state.withLock(\.last))
        try await scene.render(shots, by: drawing.studio, into: picture, pace: pace)
        let isFinished = isRested && (!gathers || scene.samples(in: live.texture) >= drawing.quality.samples)
        return state.withLock { held in
            (held.last, held.isFinished) = (live.texture, isFinished)
            held.pictures += 1
            return Picture(
                texture: live.texture, depths: depths?.texture, identities: identities?.texture, isFinished: isFinished, number: held.pictures, canvases: [live, depths, identities].compactMap(\.self))
        }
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
            state.withLock { held in (held.scene, held.last) = (scene, nil) }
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
