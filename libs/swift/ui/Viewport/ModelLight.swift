internal import IdentifiedCollections
public import Materials
internal import MaterialsLayout
internal import MemberwiseInit
internal import Meshes
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelLight: Sendable {
    @Init(label: "_") public var studio: Studio
    public var origin: SIMD3<Double>? = nil
    public var gain: Float = 1
    public var surroundings: Float = 0
    public var shade: Float = 0.35
    public var scale: Double = 1
    public var quality: MaterialViewport.Quality = MaterialViewport.Quality()
}

extension ModelLight: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.studio === rhs.studio && (lhs.origin, lhs.gain, lhs.surroundings, lhs.shade, lhs.scale, lhs.quality) == (rhs.origin, rhs.gain, rhs.surroundings, rhs.shade, rhs.scale, rhs.quality)
    }
}

// --- [LIGHTING] ------------------------------------------------------------------------

final class LitModel: Sendable {
    struct Subject: Equatable, Sendable {
        let pose: CameraPose
        let size: SIMD2<Int>
        let numbering: ModelNumbering
        let light: ModelLight
        let revision: UInt64
        let surfaces: [Bool]
        let scene: ModelScene

        init(_ bodies: ModelBodies, shown surfaces: [Bool], by light: ModelLight, from pose: CameraPose, width: Int, height: Int) {
            func scaled(_ side: Int) -> Int { max(1, Int((Double(side) * min(max(light.scale, 0), 1)).rounded(.up))) }
            (self.pose, size, self.surfaces) = (pose, SIMD2(scaled(width), scaled(height)), surfaces)
            (numbering, revision) = (bodies.numbering, light.studio.revision)
            scene = ModelScene(bodies.scene.objects, materials: bodies.scene.materials)
            self.light = ModelLight(light.studio, origin: light.origin, quality: light.quality)
        }
    }

    final class Shown: Sendable {
        let subject: Subject
        let camera: Camera
        let picture: MaterialViewport.Picture

        init(_ picture: MaterialViewport.Picture, of subject: Subject, from camera: Camera) { (self.picture, self.subject, self.camera) = (picture, subject, camera) }

        func lit(numbered numbering: ModelNumbering) -> SurfaceLit? {
            picture.depths.map { depths in SurfaceLit(picture.texture, depths: depths, identities: subject.numbering == numbering ? picture.identities : nil, camera: camera) }
        }
    }

    private struct State: Sendable {
        var wanted: Subject?
        var drawn: Subject?
        var drawing: Task<Result<Void, RenderingError>, Never>?
        var shown: Shown?
        var refused: (subject: Subject, error: RenderingError)?

        var overtaken: Task<Result<Void, RenderingError>, Never>? { drawn != wanted && shown?.subject == drawn ? drawing : nil }
    }

    private let shared: SharedLight
    private let state = Mutex(State())

    init(_ shared: SharedLight) { self.shared = shared }

    func shown(for subject: Subject) throws(RenderingError) -> (light: Shown?, isRefining: Bool) {
        let held = state.withLock { held in
            held.wanted = subject
            let isWhole = held.shown.map { shown in shown.picture.isFinished && shown.subject == subject } ?? false
            let refused = held.refused.flatMap { refused in refused.subject == subject ? refused.error : nil }
            let isStarting = held.drawn == nil && !isWhole && refused == nil
            held.drawn = isStarting ? subject : held.drawn
            return (shown: held.shown, refused: refused, isStarting: isStarting, isWhole: isWhole, overtaken: held.overtaken)
        }
        held.overtaken?.cancel()
        switch held.isStarting {
        case true: Task { [self] in await follow(subject) }
        case false: ()
        }
        switch held.refused {
        case let error?: throw error
        case nil: return (held.shown, !held.isWhole)
        }
    }

    private func follow(_ first: Subject) async {
        var subject = first
        while let following = await next(after: subject) { subject = following }
    }

    private func next(after subject: Subject) async -> Subject? {
        let drawing = Task { [self] in await Result { () async throws(RenderingError) in try await draw(subject) } }
        state.withLock { held in held.drawing = drawing }
        let outcome = await drawing.value
        return state.withLock { held in
            held.drawing = nil
            held.refused =
                switch outcome {
                case .success, .failure(.cancelled): nil
                case .failure(let error): (subject, error)
                }
            held.drawn = held.wanted == subject ? nil : held.wanted
            return held.drawn
        }
    }

    private func draw(_ subject: Subject) async throws(RenderingError) {
        let bounds = subject.scene.bounds
        let origin = subject.light.origin ?? shared.origin(of: bounds)
        switch Camera(subject.pose, aspect: Double(subject.size.x) / Double(subject.size.y), from: origin, holding: [bounds]) {
        case nil: throw .unmet(.parameters)
        case let camera?:
            try await shared.viewport.draw(
                subject.shapes(from: origin), .camera(camera), by: subject.light.studio, width: subject.size.x, height: subject.size.y, quality: subject.light.quality, isIdentified: true
            ) { [self] picture in
                let overtaken = state.withLock { held in
                    held.shown = Shown(picture, of: subject, from: camera)
                    return held.overtaken
                }
                overtaken?.cancel()
            }
        }
    }
}

final class SharedLight: Sendable {
    let viewport = MaterialViewport()
    private let held = Mutex<SIMD3<Double>?>(nil)

    func origin(of bounds: BoundingBox) -> SIMD3<Double> {
        held.withLock { held in
            let center = bounds.isEmpty ? .zero : bounds.center
            let origin = held.flatMap { origin in simd_distance(origin, center) <= simd_distance(bounds.minimum, bounds.maximum) ? origin : nil } ?? center
            held = origin
            return origin
        }
    }
}

// --- [SHAPES] --------------------------------------------------------------------------

extension LitModel.Subject {
    fileprivate func shapes(from origin: SIMD3<Double>) -> [MaterialScene.Shape] {
        zip(zip(scene.objects, numbering.members), surfaces).filter { drawn, isShown in isShown && !drawn.0.isHidden && drawn.0.mesh.triangleCount > 0 }.map { drawn, _ in
            let (object, member) = drawn
            let (x, y, z, place) = (object.transform * object.mesh.placement).columns
            func axis(_ column: SIMD4<Double>) -> packed_float3 { packed_float3(SIMD3<Float>(simd_make_double3(column))) }
            let surfaces = (0..<object.mesh.slotCount).map { slot in (object.material(at: slot).flatMap { id in scene.materials[id: id] } ?? ModelMaterial(id: 0)).lit }
            var body = MaterialScene.Mesh(object.mesh)
            body.frame = mesh_frame(x: axis(x), y: axis(y), z: axis(z), origin: .init())
            var shape = MaterialScene.Shape(surfaces, as: .mesh(body), identities: member.slots)
            (shape.center, shape.object) = (SIMD3<Float>(simd_make_double3(place) - origin), member.firstPart)
            return shape
        }
    }
}

extension MaterialScene.Mesh { public init(_ mesh: SurfaceMesh) { unsafe self.init(lending: { unsafe mesh.body }) } }

extension ModelMaterial {
    fileprivate var lit: MaterialSurface {
        switch surface {
        case let surface?: surface
        case nil: .uniform(plain)
        }
    }

    private var plain: material_texel {
        var texel = material_texel_unformed()
        (texel.surface.base, texel.surface.opacity) = (SIMD4(color.x, color.y, color.z, 1), color.w)
        return texel
    }
}
