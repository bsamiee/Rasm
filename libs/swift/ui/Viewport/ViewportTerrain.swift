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
internal import ViewportLayout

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
    }

    public var heights: any MTLTexture
    public var cell: SIMD2<Float>
    public var rise: Float = 1
}

// --- [CONTOURS]

extension TerrainLines {
    public func water(below shore: Float, first: Float, growth: Float, count: Int, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.require(count > 0 && count <= Int(vector_level_limit), .parameters)
        let water = viewport_water_lines(cell: cell, shore: shore, first: first, growth: growth)
        let plan = Pass.Plan(unsafe viewport_water_lines_plan, water, reading: [viewport_water_role.heights: .texture(heights)], making: [.field], library: ViewportSurfaces.library)
        let result = try await plan.run(label: "Viewport.Water", on: ring)
        switch result?[viewport_water_role.field]?.texture {
        case nil: throw .unmet(.parameters)
        case let field?:
            let lines = try await VectorContours(levels: (1...count).map { Float($0) }).traced(in: field, on: ring)
            return lines.map { level, path in (level + 1, path) }
        }
    }

    public func hachures(_ pen: Hachures, from levels: [Float], rings: Int, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        let ordered = Set(levels).sorted()
        try RenderingError.require(rings > 0 && rings < ordered.count, .parameters)
        let contours = try await VectorContours(levels: Array(ordered.dropFirst(rings))).traced(in: heights, on: ring)
        let starts = contours.flatMap { index, path in
            let top = ordered[index + rings]
            return pen.starts(on: path, level: top, fall: top - ordered[index])
        }
        return try await drawn(starts, by: pen, on: ring)
    }

    public func hachures(_ pen: Hachures, across ledges: [VectorPath], fall: Float, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.require(fall > 0 && fall.isFinite, .parameters)
        return try await drawn(ledges.flatMap { path in pen.starts(on: path, level: .nan, fall: fall) }, by: pen, on: ring)
    }

    private func drawn(_ starts: [viewport_hachure], by pen: Hachures, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        let settings = viewport_hachures(cell: cell, light: packed_float3(pen.light), rise: rise, minimum: pen.minimum, step: pen.step, steps: pen.steps, count: UInt32(clamping: starts.count))
        let reading: [viewport_hachure_role: Pass.Plan.Resource?] = [.heights: .texture(heights), .starts: .array(starts)]
        let plan = Pass.Plan(unsafe viewport_hachures_plan, settings, reading: reading, making: [.paths, .joints], library: ViewportSurfaces.library)
        let results = try await starts.isEmpty ? nil : plan.run(label: "Viewport.Hachures", on: ring)
        let joints = results?[viewport_hachure_role.joints]?.buffer?.rows(of: vector_joint.self) ?? []
        let paths = results?[viewport_hachure_role.paths]?.buffer?.rows(of: vector_ribbon_path.self) ?? []
        return paths.prefix(starts.count).filter { $0.joint_count > 1 }.map { path in
            let points = joints[Int(path.first_joint)..<Int(path.first_joint + path.joint_count)].map { joint in VectorLine.Point(SIMD2(joint.position.x, joint.position.y), width: joint.width) }
            return VectorLine(points, stroke: pen.stroke, color: pen.color)
        }
    }
}

extension TerrainLines.Hachures {
    fileprivate func starts(on path: VectorPath, level: Float, fall: Float) -> [viewport_hachure] {
        path.placements(every: spacing).map { mark in viewport_hachure(place: mark.place, tangent: mark.tangent, level: level, fall: fall) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public init(over heights: any MTLTexture, version: UInt64? = nil, cell: SIMD2<Double>, rise: Float = 1, width: Int, height: Int, pixel: Float = 1, graph: inout PassGraph) throws(RenderingError) {
        let span: SIMD2<Double> = cell * SIMD2(Double(heights.width), Double(heights.height))
        let middle: SIMD3<Double> = SIMD3(span.x, -span.y, 0) / 2
        let pose = CameraPose(eye: middle + SIMD3(0, 0, span.max()), target: middle, up: SIMD3(0, 1, 0), lens: .parallel(height: span.y))
        switch pose.flatMap({ pose in Camera(pose, aspect: span.x / span.y) }) {
        case nil: throw .unmet(.parameters)
        case let camera?:
            let positions = try Self.plane(.rgba32Float, SIMD2(width, height), label: "Viewport.Terrain", graph: &graph)
            let normals = try Self.plane(.rgba16Float, SIMD2(width, height), label: "Viewport.Terrain", graph: &graph)
            let ground = viewport_terrain(
                camera: try camera.view(width: width, height: height), plane: ViewportPlane.ground.record(from: camera.origin), cell: SIMD2<Float>(cell), rise: rise, steps: 1,
                identity: viewport_identity())
            let (columns, rows) = (UInt32(heights.width), UInt32(heights.height))
            let writing: [viewport_terrain_role: Pass.Plan.Resource] = [.positions: .texture(positions), .normals: .texture(normals)]
            try graph.encode(
                Pass.Plan(size: SIMD2(width, height), reading: [viewport_terrain_role.heights: .texture(heights, version: version)], writing: writing, library: Self.library) {
                    request, storage, size, refusal in
                    unsafe withUnsafePointer(to: viewport_terrain_view(suns: nil, terrain: ground, exposure: .standard, columns: columns, rows: rows, mapped: 1)) { view in
                        unsafe viewport_terrain_plan(view, request, storage, size, refusal)
                    }
                })
            self.init(points: .positions(positions), normals: normals, camera: camera, pixel: pixel)
        }
    }

    public func hillshaded(
        in colors: ColorScale, by lights: [(toward: SIMD3<Float>, weight: Float)], ambient: Float = 0.25, strength: Float = 1, aspect: Float = 0.25, into picture: any MTLTexture,
        resolving context: EffectContext = .idle, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let shone = try lights.filter { light in light.weight > 0 }.map { light throws(RenderingError) -> (toward: SIMD3<Float>, weight: Float) in
            (toward: try packed_float3(light.toward).unit().vector, weight: light.weight)
        }
        let whole: Float = shone.reduce(0) { sum, light in sum + light.weight }
        let flat: Float = shone.reduce(0) { sum, light in
            let facing: Float = max(light.toward.z, 0)
            return sum + light.weight * facing
        }
        let lit: Float = 1 - min(max(ambient, 0), 1)
        let depth: Float = min(max(strength, 0), 1) * lit
        let level: Float = whole > 0 ? 1 - depth + depth * flat / whole : 1
        let lamps = shone.map { light in shading_light.distant(toward: light.toward, irradiance: SIMD3(repeating: light.weight / whole)) }
        let shade = viewport_measure.standard.with { measure in (measure.reading, measure.ambient, measure.aspect) = (.light, 1e-6, aspect) }
        let light = try Self.plane(.rg32Float, SIMD2(picture.width, picture.height), label: "Viewport.Shade", graph: &graph)
        return [.plan(try measured(shade, under: lamps, into: light))]
            + (try colored(by: .standard, in: colors, lit: (picture: light, levels: SIMD2(1 - depth, level)), into: picture, resolving: context, graph: &graph))
    }
}
