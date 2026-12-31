internal import Containers
public import Effects
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import Vector
internal import VectorLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TerrainLines: Sendable {
    @MemberwiseInit(.public) public struct Hachures: Sendable {
        public var spacing: Float
        public var stroke: VectorStroke
        public var color: SIMD4<Float>
        public var light: SIMD3<Float>
        public var minimum: Float = 0
        public var step: Float = 1
        public var steps: UInt32 = 64

        fileprivate func starts(on path: VectorPath, level: Float, fall: Float) -> [viewport_hachure] {
            path.placements(every: spacing).map { mark in viewport_hachure(place: mark.place, tangent: mark.tangent, level: level, fall: fall) }
        }
    }

    public var heights: any MTLTexture
    public var cell: SIMD2<Double>
    public var rise: Float = 1
    public var plane: ViewportPlane = .ground
    public var steps: UInt32 = viewport_terrain_most_steps
    public var identity: viewport_identity? = nil
    public var version: UInt64? = nil
}

// --- [GROUND]

extension TerrainLines {
    public var overhead: ViewportCamera {
        get throws(RenderingError) {
            let span: SIMD2<Double> = cell * SIMD2(Double(heights.width), Double(heights.height))
            let middle: SIMD3<Double> = plane.origin + (span.x * plane.across - span.y * plane.up) / 2
            let pose = CameraPose(eye: middle + plane.normal * span.max(), target: middle, up: plane.up, lens: .parallel(height: span.y))
            switch pose.flatMap({ pose in Camera(pose, aspect: span.x / span.y, from: middle) }) {
            case let camera?: return ViewportCamera(camera)
            case nil: throw .unmet(.parameters)
            }
        }
    }

    fileprivate func seen(by camera: ViewportCamera?) throws(RenderingError) -> ViewportCamera {
        switch camera {
        case let camera?: camera
        case nil: try overhead
        }
    }

    public func terrain(
        from camera: ViewportCamera? = nil, size: SIMD2<Int>, path: [(toward: SIMD3<Float>, light: Float)]? = nil, as exposure: viewport_exposure = .standard,
        reading: [viewport_terrain_role: any MTLTexture] = [:], writing: [viewport_terrain_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let seen = try seen(by: camera)
        let view = try seen.views(over: size).local
        let suns: [viewport_sun] = try path.map { path throws(RenderingError) in try exposure.risen(path) } ?? []
        let received = try exposure.held.with { record throws(RenderingError) in
            (record.camera, record.up, record.suns, record.rays) = (view, try exposure.up.unit(), UInt32(suns.count), exposure.rays)
        }
        let ground = viewport_terrain(camera: view, plane: try plane.record(from: seen.origin), cell: SIMD2<Float>(cell), rise: rise, steps: steps, identity: identity ?? viewport_identity())
        var given: [viewport_terrain_role: Pass.Plan.Resource] = reading.mapValues { texture in .texture(texture) }
        given[.heights] = .texture(heights, version: version)
        return unsafe Pass.Plan(viewport_terrain_plan, size: size, reading: given, writing: writing.mapValues { texture in .texture(texture) }, library: EffectLibrary.planLibrary) {
            [columns = UInt32(heights.width), rows = UInt32(heights.height), mapped = camera == nil ? 1 : 0] arena in
            unsafe viewport_terrain_view(suns: arena.buffer(suns), terrain: ground, exposure: received, columns: columns, rows: rows, mapped: UInt32(mapped))
        }
    }
}

// --- [CONTOURS]

extension TerrainLines {
    public func water(below shore: Float, first: Float, growth: Float, count: Int, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.require(count > 0 && count <= Int(vector_level_limit), .parameters)
        let water = viewport_water_lines(cell: SIMD2<Float>(cell), shore: shore, first: first, growth: growth)
        let plan = Pass.Plan(unsafe viewport_water_lines_plan, water, reading: [viewport_water_role.heights: .texture(heights)], making: [.field], library: EffectLibrary.planLibrary)
        let results = try await plan.run(label: "Viewport.Water", on: ring)
        switch results[viewport_water_role.field]?.texture {
        case nil: throw .unavailable(.plan)
        case let field?:
            let lines = try await VectorContours(levels: (1...count).map { level in Float(level) }).traced(in: field, on: ring)
            return lines.map { level, path in (level + 1, path) }
        }
    }

    public func hachures(_ pen: Hachures, from levels: [Float], rings: Int, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        let ordered = Set(levels).sorted()
        try RenderingError.require(levels.allSatisfy(\.isFinite) && rings > 0 && rings < ordered.count, .parameters)
        let contours = try await VectorContours(levels: Array(ordered.dropFirst(rings))).traced(in: heights, on: ring)
        let starts = contours.flatMap { index, path in pen.starts(on: path, level: ordered[index + rings], fall: ordered[index + rings] - ordered[index]) }
        return try await drawn(starts, by: pen, on: ring)
    }

    public func hachures(_ pen: Hachures, across ledges: [VectorPath], fall: Float, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.require(fall > 0, .parameters)
        return try await drawn(ledges.flatMap { path in pen.starts(on: path, level: .nan, fall: fall) }, by: pen, on: ring)
    }

    public func hachures(_ pen: Hachures, starts: [viewport_hachure]) throws(RenderingError) -> Pass.Plan {
        let isPlaced = starts.allSatisfy { start in start.place.isFinite && start.tangent.isFinite && !start.level.isInfinite && start.fall > 0 && start.fall.isFinite }
        try RenderingError.require(isPlaced, .parameters)
        let settings = viewport_hachures(
            cell: SIMD2<Float>(cell), light: packed_float3(pen.light), rise: rise, minimum: pen.minimum, step: pen.step, steps: pen.steps, count: UInt32(clamping: starts.count))
        let reading: [viewport_hachure_role: Pass.Plan.Resource?] = [.heights: .texture(heights), .starts: .array(starts)]
        return Pass.Plan(unsafe viewport_hachures_plan, settings, reading: reading, making: [.paths, .joints], library: EffectLibrary.planLibrary)
    }

    private func drawn(_ starts: [viewport_hachure], by pen: Hachures, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        switch starts.count {
        case 0: return []
        default:
            let results = try await hachures(pen, starts: starts).run(label: "Viewport.Hachures", on: ring)
            let paths = try unsafe results.rows(of: vector_ribbon_path.self, for: viewport_hachure_role.paths, in: starts.indices)
            return try paths.filter { path in path.joint_count > 1 }.map { path throws(RenderingError) -> VectorLine in
                let first = Int(path.first_joint)
                let joints = try unsafe results.rows(of: vector_joint.self, for: viewport_hachure_role.joints, in: first..<(first + Int(path.joint_count)))
                return VectorLine(joints.map { joint in VectorLine.Point(SIMD2(joint.position.x, joint.position.y), width: joint.width) }, stroke: pen.stroke, color: pen.color)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public init(over ground: TerrainLines, from camera: ViewportCamera? = nil, width: Int, height: Int, graph: inout PassGraph) throws(RenderingError) {
        func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture { try graph.texture(.plane(format, over: SIMD2(width, height)), label: "Viewport.Terrain") }
        let (positions, normals) = (try plane(.rgba32Float), try plane(.rgba16Float))
        let identities = try ground.identity == nil ? nil : plane(.rg32Uint)
        var results: [viewport_terrain_role: any MTLTexture] = [.positions: positions, .normals: normals]
        results[.identities] = identities
        try graph.encode(ground.terrain(from: camera, size: SIMD2(width, height), writing: results))
        try self.init(points: .positions(positions), normals: normals, identities: identities, camera: ground.seen(by: camera))
    }

    public func hillshaded(
        in colors: ColorScale, by reading: Reading = Reading(), under lights: [(toward: SIMD3<Float>, weight: Float)], normal: SIMD3<Float> = SIMD3(0, 0, 1), ambient: Float = 0.25,
        strength: Float = 1, aspect: Float = 0.25, into picture: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> [Pass] {
        let ground = try packed_float3(normal).unit()
        try RenderingError.require(lights.allSatisfy(\.weight.isFinite), .parameters)
        let shone = try lights.filter { light in light.weight > 0 }.map { light throws(RenderingError) in (toward: SIMD3<Float>(try packed_float3(light.toward).unit()), weight: light.weight) }
        let whole: Float = shone.reduce(0) { sum, light in sum + light.weight }
        let flat: Float = shone.reduce(0) { sum, light in sum + light.weight / whole * max(simd_dot(light.toward, SIMD3<Float>(ground)), 0) }
        let depth: Float = shone.isEmpty ? 0 : min(max(strength, 0), 1) * (1 - min(max(ambient, 0), 1))
        let lamps = shone.map { light in SceneLamp(.distant(toward: light.toward, irradiance: SIMD3(repeating: light.weight / whole))) }
        let shade = viewport_measure.standard.with { measure in (measure.reading, measure.axis, measure.ambient, measure.aspect) = (.light, ground, 1e-6, aspect) }
        return [
            .transient(.plane(.rg32Float, over: picture.extent), label: "Viewport.Shade") { light throws(RenderingError) in
                Pass.plan(try measured(Reading(shade, lamps: lamps), into: light))
                colored(by: reading, in: colors, lit: (picture: light, levels: SIMD2(1 - depth, 1 - depth + depth * flat)), into: picture, resolving: context)
            }
        ]
    }
}
