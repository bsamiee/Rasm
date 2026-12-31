internal import Containers
public import Effects
internal import Encoding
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

        fileprivate func starts(on path: VectorPath, level: Float, fall: Float) throws(RenderingError) -> [viewport_hachure] {
            try path.placements(every: spacing).map { mark in viewport_hachure(place: mark.place, tangent: mark.tangent, level: level, fall: fall) }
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
    private var packedCell: SIMD2<Float> {
        get throws(RenderingError) {
            let spacing = SIMD2<Float>(cell)
            try RenderingError.require(spacing.isFinite && spacing.min() >= .leastNormalMagnitude, .parameters)
            return spacing
        }
    }

    public var overhead: ViewportCamera {
        get throws(RenderingError) {
            try RenderingError.require(cell.isFinite && cell.min() > 0, .parameters)
            let span: SIMD2<Double> = cell * SIMD2(Double(heights.width), Double(heights.height))
            let middle: SIMD3<Double> = plane.origin + (span.x * plane.across - span.y * plane.up) / 2
            let pose = CameraPose(eye: middle + plane.normal * span.max(), target: middle, up: plane.up, lens: .parallel(height: span.y))
            return try ViewportCamera(RenderingError.require(pose.flatMap { pose in Camera(pose, aspect: span.x / span.y, from: middle) }, or: .unmet(.parameters)))
        }
    }

    public func terrain(
        from camera: ViewportCamera? = nil, size: SIMD2<Int>, path: [(toward: SIMD3<Float>, light: Float)]? = nil, as exposure: viewport_exposure = .standard,
        reading: [viewport_terrain_role: any MTLTexture] = [:], writing: [viewport_terrain_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let inputs: Set<viewport_terrain_role> = [.positions, .normals, .ceilings, .before]
        let outputs: Set<viewport_terrain_role> = [.positions, .normals, .identities, .ceilings, .total, .exposure]
        try RenderingError.require(!writing.isEmpty && inputs.isSuperset(of: reading.keys) && outputs.isSuperset(of: writing.keys) && Set(reading.keys).isDisjoint(with: writing.keys), .parameters)
        let seen = try seen(by: camera)
        let view = try seen.views(over: size).local
        let pyramid = reading[.ceilings] ?? writing[.ceilings]
        try RenderingError.requireMatchingExtent([pyramid].compactMap(\.self), heights)
        try pyramid?.requireFormat(.r32Float)
        let levels = Int.bitWidth - max(heights.width, heights.height).leadingZeroBitCount
        try RenderingError.require(pyramid == nil || pyramid?.mipmapLevelCount == levels, .matchingExtent)
        try reading[.before]?.requireFormat(.rg32Float)
        try writing[.total]?.requireFormat(.rg32Float)
        try writing[.exposure]?.requireFormat(.rg32Float)
        let lights = writing[.total] != nil || writing[.exposure] != nil
        let suns: [viewport_sun] = try (lights ? path : nil).map { path throws(RenderingError) in try exposure.risen(path) } ?? []
        try RenderingError.require(none: viewport_exposure.refusals(of: Double(suns.count), at: \.suns))
        let received = try (lights ? exposure.held : .standard).with { record throws(RenderingError) in
            (record.camera, record.up, record.suns) = (view, try record.up.unit(), UInt32(suns.count))
            record.rays = exposure.rays == 0 ? 0 : record.rays
        }
        let ground = viewport_terrain(camera: view, plane: try plane.record(from: seen.origin), cell: try packedCell, rise: rise, steps: steps, identity: identity ?? viewport_identity())
        var given: [viewport_terrain_role: Pass.Plan.Resource] = reading.mapValues { texture in .texture(texture) }
        given[.heights] = .texture(heights, version: version)
        return unsafe Pass.Plan(viewport_terrain_plan, size: size, reading: given, writing: writing.mapValues { texture in .texture(texture) }, library: EffectLibrary.planLibrary) {
            [columns = UInt32(heights.width), rows = UInt32(heights.height), mapped = camera == nil ? 1 : 0] arena in
            unsafe viewport_terrain_view(suns: arena.buffer(suns), terrain: ground, exposure: received, columns: columns, rows: rows, mapped: UInt32(mapped))
        }
    }

    fileprivate func seen(by camera: ViewportCamera?) throws(RenderingError) -> ViewportCamera {
        switch camera {
        case let camera?: camera
        case nil: try overhead
        }
    }
}

// --- [CONTOURS]

extension TerrainLines {
    public func water(below shore: Float, first: Float, growth: Float, count: Int, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        let sides = 2...min(Int(Int16.max), Int(shading_grid_longest_side))
        try RenderingError.require((1...Int(vector_level_limit)).contains(count) && sides.contains(heights.width) && sides.contains(heights.height), .parameters)
        try RenderingError.require(shore.isFinite && first.isFinite && first >= .leastNormalMagnitude && growth.isFinite && growth >= 0, .parameters)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        let water = viewport_water_lines(cell: try packedCell, shore: shore, first: first, growth: growth)
        let plan = Pass.Plan(unsafe viewport_water_lines_plan, water, reading: [viewport_water_role.heights: .texture(heights, version: version)], making: [.field], library: EffectLibrary.planLibrary)
        let results = try await plan.run(label: "Viewport.Water", on: ring)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        let field = try RenderingError.require(results[viewport_water_role.field]?.texture, or: .unavailable(.plan))
        let lines = try await VectorContours(levels: (1...count).map { level in Float(level) }).traced(in: field, on: ring)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        return lines.map { level, path in (level + 1, path) }
    }

    public func hachures(_ pen: Hachures, from levels: [Float], rings: Int, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.require(pen.spacing.isFinite && pen.spacing > 0, .parameters)
        try RenderingError.require(levels.allSatisfy(\.isFinite), .parameters)
        let ordered = Set(levels).sorted()
        try RenderingError.require(rings > 0 && rings < ordered.count && ordered.count - rings <= Int(vector_level_limit), .parameters)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        let contours = try await VectorContours(levels: Array(ordered.dropFirst(rings))).traced(in: heights, on: ring)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        let starts = try contours.map { index, path throws(RenderingError) in
            let fall = ordered[index + rings] - ordered[index]
            try RenderingError.require(fall.isFinite, .parameters)
            return try pen.starts(on: path, level: ordered[index + rings], fall: fall)
        }.flatMap(\.self)
        return try await drawn(starts, by: pen, on: ring)
    }

    public func hachures(_ pen: Hachures, across ledges: [VectorPath], fall: Float, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.require(fall > 0 && fall.isFinite && pen.spacing.isFinite && pen.spacing > 0, .parameters)
        try RenderingError.require(!Task.isCancelled, .cancelled)
        let starts = try ledges.map { path throws(RenderingError) in try pen.starts(on: path, level: .nan, fall: fall) }.flatMap(\.self)
        return try await drawn(starts, by: pen, on: ring)
    }

    public func hachures(_ pen: Hachures, starts: [viewport_hachure]) throws(RenderingError) -> Pass.Plan {
        let isPlaced = starts.allSatisfy { start in start.place.isFinite && start.tangent.isFinite && !start.level.isInfinite && start.fall > 0 && start.fall.isFinite }
        try RenderingError.require(isPlaced && !starts.isEmpty && pen.light.isFinite, .parameters)
        let limit = min(Int(UInt32.max), heights.device.maxBufferLength / MemoryLayout<vector_joint>.stride) / (Int(pen.steps) + 1)
        try RenderingError.require(starts.count <= limit, .capacity(starts.count, limit: limit))
        let settings = viewport_hachures(cell: try packedCell, light: packed_float3(pen.light), rise: rise, minimum: pen.minimum, step: pen.step, steps: pen.steps, count: UInt32(starts.count))
        try RenderingError.require(none: settings.refusals)
        let reading: [viewport_hachure_role: Pass.Plan.Resource?] = [.heights: .texture(heights, version: version), .starts: .array(starts)]
        return Pass.Plan(unsafe viewport_hachures_plan, settings, size: heights.extent, reading: reading, making: [.paths, .joints], library: EffectLibrary.planLibrary)
    }

    private func drawn(_ starts: [viewport_hachure], by pen: Hachures, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.require(!Task.isCancelled, .cancelled)
        func read() async throws(RenderingError) -> [VectorLine] {
            let results = try await hachures(pen, starts: starts).run(label: "Viewport.Hachures", on: ring)
            try RenderingError.require(!Task.isCancelled, .cancelled)
            try RenderingError.require(results[viewport_hachure_role.joints]?.buffer != nil, .unavailable(.plan))
            let room = Int(pen.steps) + 1
            return try unsafe results.withRows(of: vector_ribbon_path.self, for: viewport_hachure_role.paths, in: starts.indices) { paths throws(RenderingError) in
                try paths.indices.map { row throws(RenderingError) -> VectorLine? in
                    try RenderingError.require(!Task.isCancelled, .cancelled)
                    let (first, count) = (Int(paths[row].first_joint), Int(paths[row].joint_count))
                    try RenderingError.require(first >= row * room && first + count <= (row + 1) * room, .region)
                    return count < 2
                        ? nil
                        : try unsafe results.withRows(of: vector_joint.self, for: viewport_hachure_role.joints, in: first..<(first + count)) { joints in
                            let points = joints.indices.map { index in VectorLine.Point(SIMD2(joints[index].position.x, joints[index].position.y), width: joints[index].width) }
                            return VectorLine(points, stroke: pen.stroke, color: pen.color)
                        }
                }.compactMap(\.self)
            }
        }
        return starts.isEmpty ? [] : try await read()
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
        strength: Float = 1, aspect: Float = 0.25, ambientFloor: Float = 1e-6, into picture: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> [Pass] {
        let ground = try packed_float3(normal).unit()
        try RenderingError.require(
            lights.allSatisfy { light in light.weight.isFinite && light.toward.isFinite } && [ambient, strength, aspect, ambientFloor].allSatisfy(\.isFinite) && ambientFloor >= 0, .parameters)
        let shone = try lights.filter { light in light.weight > 0 }.map { light throws(RenderingError) in (toward: SIMD3<Float>(try packed_float3(light.toward).unit()), weight: light.weight) }
        try RenderingError.require(none: viewport_measure.refusals(of: Double(shone.count), at: \.lamps))
        let whole = shone.reduce(0.0) { sum, light in sum + Double(light.weight) }
        let flat = Float(shone.reduce(0.0) { sum, light in sum + Double(light.weight) / whole * Double(max(simd_dot(light.toward, SIMD3<Float>(ground)), 0)) })
        let depth: Float = shone.isEmpty ? 0 : min(max(strength, 0), 1) * (1 - min(max(ambient, 0), 1))
        let lamps = shone.map { light in SceneLamp(.distant(toward: light.toward, irradiance: SIMD3(repeating: Float(Double(light.weight) / whole)))) }
        let shade = viewport_measure.standard.with { measure in (measure.reading, measure.axis, measure.ambient, measure.aspect) = (.light, ground, ambientFloor, aspect) }
        let selected = reading.measure.reading == .light && reading.lamps.isEmpty ? Reading(reading.measure, datum: reading.datum, lamps: lamps, scene: reading.scene) : reading
        let shared = selected.measure == shade && selected.lamps == lamps
        return depth == 0
            ? colored(by: selected, in: colors, into: picture, resolving: context)
            : [
                .transient(.plane(.rg32Float, over: picture.extent), label: "Viewport.Shade") { light throws(RenderingError) in
                    Pass.plan(try measured(Reading(shade, lamps: lamps), into: light))
                    let lighting = (picture: light, levels: SIMD2(1 - depth, 1 - depth + depth * flat))
                    shared
                        ? [try colors.pass(light, covering: .y, lit: lighting, into: picture, resolving: context)] : colored(by: selected, in: colors, lit: lighting, into: picture, resolving: context)
                }
            ]
    }
}
