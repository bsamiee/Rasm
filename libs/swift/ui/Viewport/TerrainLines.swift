internal import Algorithms
internal import Concurrency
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
        public var tint: FieldResponse? = nil
        public var minimum: Float = 0
        public var step: Float = 1
        public var steps: UInt32 = 64
    }

    public var heights: any MTLTexture
    public var cell: SIMD2<Double>
    public var rise: Float = 1
    public var plane: ViewportPlane = .ground
    public var steps: UInt32 = viewport_terrain_most_steps
    public var identity: viewport_identity? = nil
    public var version: UInt64? = nil
}

// --- [GROUND] --------------------------------------------------------------------------

extension TerrainLines {
    private var packedCell: SIMD2<Float> {
        get throws(RenderingError) {
            let spacing = SIMD2<Float>(cell)
            try RenderingError.require(spacing.isFinite && spacing.min() >= .leastNormalMagnitude, .parameters)
            try RenderingError.require(heights.textureType == .type2D, .textureType(.type2D))
            try RenderingError.require(heights.pixelFormat.layout.sampled == .float, .parameters)
            try RenderingError.require(heights.allows(.shaderRead), .textureUsage(.shaderRead))
            return spacing
        }
    }

    public var overhead: ViewportCamera {
        get throws(RenderingError) {
            let span = cell * SIMD2<Double>(heights.extent)
            try RenderingError.require(span.isFinite && span.min() > 0, .parameters)
            let middle = plane.point(at: SIMD2(span.x, -span.y) / 2)
            let pose = CameraPose(eye: middle + plane.normal * span.max(), target: middle, up: plane.up, lens: .parallel(height: span.y))
            return try ViewportCamera(RenderingError.require(pose.flatMap { pose in Camera(pose, aspect: span.x / span.y, from: middle) }, or: .unmet(.parameters)))
        }
    }

    public func terrain(
        from camera: ViewportCamera? = nil, size: SIMD2<Int>, path: [(toward: SIMD3<Float>, light: Float)]? = nil, as exposure: viewport_exposure = .standard,
        reading: [viewport_terrain_role: any MTLTexture] = [:], writing: [viewport_terrain_role: any MTLTexture] = [:], making: Set<viewport_terrain_role> = []
    ) throws(RenderingError) -> Pass.Plan { try projected(from: camera, size: size, path: path, as: exposure, reading: reading, writing: writing, making: making).plan }

    fileprivate func projected(
        from camera: ViewportCamera?, size: SIMD2<Int>, path: [(toward: SIMD3<Float>, light: Float)]? = nil, as exposure: viewport_exposure = .standard,
        reading: [viewport_terrain_role: any MTLTexture], writing: [viewport_terrain_role: any MTLTexture], making: Set<viewport_terrain_role> = []
    ) throws(RenderingError) -> (camera: ViewportCamera, plan: Pass.Plan) {
        let wanted = making.union(writing.keys)
        try RenderingError.require(!wanted.isEmpty && wanted.isDisjoint(with: [.heights, .before, .depths]), .parameters)
        try RenderingError.require(Set(reading.keys).isSubset(of: [.positions, .normals, .identities, .depths, .ceilings, .before]), .parameters)
        try RenderingError.require(wanted.isDisjoint(with: reading.keys) && making.isDisjoint(with: writing.keys), .parameters)
        let extent = heights.extent
        try RenderingError.require(extent.max() <= Int(shading_grid_longest_side) && rise.isFinite && rise >= 0 && (1...viewport_terrain_most_steps).contains(steps), .parameters)
        let seen =
            switch camera {
            case let camera?: camera
            case nil: try overhead
            }
        let view = try seen.views(over: size).local
        let ground = viewport_terrain(camera: view, plane: try plane.record(from: seen.origin), cell: try packedCell, rise: rise, steps: steps, identity: identity ?? viewport_identity())
        try RenderingError.require(none: ground.identity.refusals)
        let targets = Array(writing.values)
        let given = [heights] + reading.values
        try RenderingError.requireCompatible(targets + reading.values, heights)
        try RenderingError.requireDisjoint(given, from: targets)
        try RenderingError.require(targets.allSatisfy { $0.allows(.shaderWrite) }, .textureUsage(.shaderWrite))
        try RenderingError.require(reading.values.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try chain(reading, writing).forEach { role, texture throws(RenderingError) in
            try RenderingError.require(texture.extent == (role == .ceilings ? extent : size), .matchingExtent)
            switch role {
            case .positions: try texture.requireFormat(.rgba32Float)
            case .normals: try texture.requireFormat(.rgba16Float)
            case .identities: try texture.requireFormat(.rg32Uint)
            case .depths: try texture.requireFormat(.r32Float, .depth32Float)
            case .before, .total, .exposure: try texture.requireFormat(.rg32Float)
            case .ceilings:
                try texture.requireFormat(.r32Float)
                try RenderingError.require(texture.mipmapLevelCount == MipPyramid.levelCount(width: extent.x, height: extent.y), .matchingExtent)
            case .heights: throw .unmet(.parameters)
            }
        }
        let lights = wanted.contains(.total) || wanted.contains(.exposure)
        let suns = try lights ? exposure.risen(path) : []
        let received =
            try lights
            ? exposure.held.with { record throws(RenderingError) in
                try RenderingError.require(none: viewport_exposure.refusals(of: Double(suns.count), at: \.suns))
                (record.camera, record.up, record.suns) = (view, try exposure.up.unit(), UInt32(suns.count))
                record.rays = exposure.rays == 0 ? 0 : record.rays
            } : viewport_exposure()
        var resources: [viewport_terrain_role: Pass.Plan.Resource] = reading.mapValues { texture in .texture(texture) }
        resources[.heights] = .texture(heights, version: version)
        let plan = unsafe Pass.Plan(
            viewport_terrain_plan, size: size, reading: resources, writing: writing.mapValues { texture in .texture(texture) }, making: making, library: EffectLibrary.planLibrary
        ) { [mapped = UInt32(camera == nil ? 1 : 0)] arena in
            unsafe viewport_terrain_view(suns: arena.buffer(suns), terrain: ground, exposure: received, columns: UInt32(extent.x), rows: UInt32(extent.y), mapped: mapped)
        }
        return (seen, plan)
    }
}

// --- [WATER] ---------------------------------------------------------------------------

extension TerrainLines {
    public func waterField(below shore: Float, first: Float, growth: Float, into field: (any MTLTexture)? = nil) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(heights.extent.max() <= Int(Int16.max), .parameters)
        let water = viewport_water_lines(cell: try packedCell, shore: shore, first: first, growth: growth)
        try RenderingError.require(none: water.refusals)
        let target = try field.map { field throws(RenderingError) -> Pass.Plan.Resource in
            try RenderingError.requireMatchingExtent([heights], field)
            try RenderingError.requireDisjoint([heights], from: field)
            try field.requireFormat(.r32Float)
            try RenderingError.require(field.allows(.shaderWrite), .textureUsage(.shaderWrite))
            return .texture(field)
        }
        return Pass.Plan(
            unsafe viewport_water_lines_plan, water, reading: [viewport_water_role.heights: .texture(heights)], writing: target.map { [.field: $0] } ?? [:], making: target == nil ? [.field] : [],
            library: EffectLibrary.planLibrary)
    }

    @concurrent public func water(below shore: Float, first: Float, growth: Float, count: Int, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.checkCancellation()
        try RenderingError.require((1...Int(vector_level_limit)).contains(count) && heights.extent.min() >= 2 && heights.extent.max() <= Int(shading_grid_longest_side), .parameters)
        try RenderingError.require(heights.device === ring.device, .sameDevice)
        let plan = try waterField(below: shore, first: first, growth: growth)
        let results = try await plan.run(label: "Viewport.Water", on: ring)
        try RenderingError.checkCancellation()
        let field = try RenderingError.require(results[viewport_water_role.field]?.texture, or: .unavailable(.plan))
        let lines = try await VectorContours(levels: (1...count).map { Float($0) }).traced(in: field, on: ring)
        try RenderingError.checkCancellation()
        return lines.map { level, path in (level + 1, path) }
    }
}

// --- [HACHURES] ------------------------------------------------------------------------

extension TerrainLines {
    @concurrent public func hachures(_ pen: Hachures, from levels: [Float], rings: Int, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.checkCancellation()
        try RenderingError.require(levels.allSatisfy(\.isFinite), .parameters)
        let ordered = Set(levels).sorted()
        try RenderingError.require(rings > 0 && rings < ordered.count && ordered.count - rings <= Int(vector_level_limit), .parameters)
        let upper = Array(ordered.dropFirst(rings))
        let falls = try zip(upper, ordered).map { high, low throws(RenderingError) in
            let fall = high - low
            try RenderingError.require(fall.isFinite && fall > 0 && (high - fall).isFinite, .parameters)
            return fall
        }
        let settings = try strokes(for: pen, placing: true)
        try RenderingError.checkCancellation()
        let contours = try await VectorContours(levels: upper).traced(in: heights, on: ring)
        return try await drawn(contours.lazy.map { index, path in (path, upper[index], falls[index]) }, by: pen, settings: settings, on: ring)
    }

    @concurrent public func hachures(_ pen: Hachures, across ledges: [VectorPath], fall: Float, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.checkCancellation()
        try RenderingError.require(fall > 0 && fall.isFinite, .parameters)
        return try await drawn(ledges.lazy.map { path in (path, Float.nan, fall) }, by: pen, settings: strokes(for: pen, placing: true), on: ring)
    }

    public func hachures(_ pen: Hachures, starts: [viewport_hachure]) throws(RenderingError) -> Pass.Plan { try plan(for: starts, settings: strokes(for: pen, placing: false)) }

    private func strokes(for pen: Hachures, placing: Bool) throws(RenderingError) -> viewport_hachures {
        try RenderingError.require(pen.light.isFinite && (!placing || pen.spacing.isFinite && pen.spacing > 0), .parameters)
        let settings = viewport_hachures(cell: try packedCell, light: packed_float3(pen.light), rise: rise, minimum: pen.minimum, step: pen.step, steps: pen.steps, count: 0)
        try RenderingError.require(none: settings.refusals)
        return settings
    }

    private func plan(for starts: [viewport_hachure], settings: viewport_hachures) throws(RenderingError) -> Pass.Plan {
        let limit = settings.capacity(on: heights.device)
        try RenderingError.require(starts.count <= limit, .capacity(starts.count, limit: limit))
        try RenderingError.require(
            starts.allSatisfy { start in start.place.isFinite && start.tangent.isFinite && start.fall.isFinite && start.fall > 0 && (start.level.isNaN || (start.level - start.fall).isFinite) },
            .parameters)
        let record = settings.with { record in record.count = UInt32(starts.count) }
        let reading: [viewport_hachure_role: Pass.Plan.Resource?] = starts.isEmpty ? [:] : [.heights: .texture(heights), .starts: .array(starts)]
        return Pass.Plan(unsafe viewport_hachures_plan, record, size: heights.extent, reading: reading, making: starts.isEmpty ? [] : [.paths, .joints], library: EffectLibrary.planLibrary)
    }

    private func drawn(_ rows: some Sequence<(VectorPath, Float, Float)>, by pen: Hachures, settings: viewport_hachures, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.checkCancellation()
        try RenderingError.require(heights.device === ring.device, .sameDevice)
        let bytes = MemoryLayout<viewport_hachure>.stride + MemoryLayout<vector_ribbon_path>.stride + settings.room * MemoryLayout<vector_joint>.stride
        let limit = min(settings.capacity(on: ring.device), PixelBudget.memory.bytes / ring.depth.rawValue / bytes)
        try RenderingError.require(limit > 0, .capacity(1, limit: limit))
        let remainder: (ArraySlice<vector_mark>, Float, Float)? = nil
        let batches = sequence(state: (current: remainder, paths: Optional(rows.makeIterator()))) { source -> Result<[viewport_hachure], RenderingError>? in
            func next() throws(RenderingError) -> (ArraySlice<vector_mark>, Float, Float)? {
                switch source.current {
                case let held?: held
                case nil:
                    try source.paths?.next().map { path, level, fall throws(RenderingError) in
                        try RenderingError.checkCancellation()
                        return (try path.placements(every: pen.spacing)[...], level, fall)
                    }
                }
            }
            do throws(RenderingError) {
                var batch: [viewport_hachure] = []
                while batch.count < limit, let (marks, level, fall) = try next() {
                    try RenderingError.checkCancellation()
                    let room = limit - batch.count
                    batch.append(contentsOf: marks.prefix(room).lazy.map { mark in viewport_hachure(place: mark.place, tangent: mark.tangent, level: level, fall: fall) })
                    source.current = marks.count > room ? (marks.dropFirst(room), level, fall) : nil
                }
                return batch.isEmpty ? nil : .success(batch)
            } catch {
                source = (nil, nil)
                return .failure(error)
            }
        }
        let lines = try await batches.concurrentMap(maxConcurrent: ring.depth.rawValue) { [self] batch async throws(RenderingError) -> [VectorLine] in
            let starts = try batch.get()
            return try await PixelBudget.memory.holding(starts.count * bytes) { () async throws(RenderingError) in
                let results = try await plan(for: starts, settings: settings).run(label: "Viewport.Hachures", on: ring)
                return try settings.lines(in: results, rows: starts.indices, by: pen)
            }
        }
        try RenderingError.checkCancellation()
        return Array(lines.joined())
    }
}

extension viewport_hachures {
    fileprivate var room: Int { Int(steps) + 1 }

    fileprivate func capacity(on device: any MTLDevice) -> Int { min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<vector_joint>.stride) / room }

    fileprivate func lines(in results: Pass.Plan.Results, rows: Range<Int>, by pen: TerrainLines.Hachures) throws(RenderingError) -> [VectorLine] {
        try RenderingError.checkCancellation()
        try RenderingError.require(results[viewport_hachure_role.joints]?.buffer != nil, .unavailable(.plan))
        return try unsafe results.withRows(of: vector_ribbon_path.self, for: viewport_hachure_role.paths, in: rows) { paths throws(RenderingError) in
            try paths.indices.map { row throws(RenderingError) -> VectorLine? in
                try RenderingError.checkCancellation()
                let (first, count) = (Int(paths[row].first_joint), Int(paths[row].joint_count))
                let end = first + count
                try RenderingError.require(first >= row * room && end <= (row + 1) * room, .region)
                return count < 2
                    ? nil
                    : try unsafe results.withRows(of: vector_joint.self, for: viewport_hachure_role.joints, in: first..<end) { joints in
                        let points = joints.indices.map { index in
                            let joint = joints[index]
                            return VectorLine.Point(SIMD2(joint.position.x, joint.position.y), width: joint.width, values: pen.tint == nil ? .one : joint.values)
                        }
                        return VectorLine(points, stroke: pen.stroke, color: pen.color, tint: pen.tint)
                    }
            }.compactMap(\.self)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public init(over ground: TerrainLines, from camera: ViewportCamera? = nil, size: SIMD2<Int>, ceilings: (any MTLTexture)? = nil, normals: Bool = true, graph: inout PassGraph) throws(RenderingError)
    {
        let reading: [viewport_terrain_role: any MTLTexture] = ceilings.map { [.ceilings: $0] } ?? [:]
        func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture { try graph.texture(.plane(format, over: size), label: "Viewport.Terrain") }
        let positions = try plane(.rgba32Float)
        let directions = try normals ? plane(.rgba16Float) : nil
        let identities = try ground.identity == nil ? nil : plane(.rg32Uint)
        let results: [viewport_terrain_role: (any MTLTexture)?] = [.positions: positions, .normals: directions, .identities: identities]
        let projected = try ground.projected(from: camera, size: size, reading: reading, writing: results.compactMapValues(\.self))
        try graph.encode(projected.plan)
        self.init(points: .positions(positions), normals: directions, identities: identities, camera: projected.camera)
    }

    public func hillshaded(
        in colors: ColorScale, by reading: Reading = Reading(), under lights: [(toward: SIMD3<Float>, weight: Float)], normal: SIMD3<Float> = SIMD3(0, 0, 1), ambient: Float = 0.25,
        strength: Float = 1, aspect: Float = 0.25, ambientFloor: Float = 1e-6, around labels: (any MTLTexture)? = nil, into picture: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> [Pass] {
        let ground = try packed_float3(normal).unit()
        try RenderingError.require(ambient.isFinite && strength.isFinite && aspect.isFinite && ambientFloor.isFinite && ambientFloor >= 0, .parameters)
        try RenderingError.require(lights.allSatisfy { $0.weight.isFinite && $0.toward.isFinite }, .parameters)
        let shone = try lights.lazy.filter { $0.weight > 0 }.map { light throws(RenderingError) in (toward: SIMD3<Float>(try packed_float3(light.toward).unit()), weight: Double(light.weight)) }
        try RenderingError.require(none: viewport_measure.refusals(of: Double(shone.count), at: \.lamps))
        let whole = shone.reduce(0.0) { sum, light in sum + light.weight }
        let depth: Float = shone.isEmpty ? 0 : min(max(strength, 0), 1) * (1 - min(max(ambient, 0), 1))
        let needsLamps = reading.measure.reading == .light && reading.lamps.isEmpty
        let lamps = depth > 0 || needsLamps ? shone.map { light in SceneLamp(.distant(toward: light.toward, irradiance: SIMD3(repeating: Float(light.weight / whole)))) } : []
        var selected = reading
        selected.lamps = needsLamps ? lamps : reading.lamps
        switch depth {
        case 0: return colored(by: selected, in: colors, around: labels, into: picture, resolving: context)
        default:
            try RenderingError.require(none: viewport_measure.refusals(of: aspect, at: \.aspect))
            let flat = Float(shone.reduce(0.0) { sum, light in sum + light.weight / whole * Double(max(simd.dot(light.toward, SIMD3<Float>(ground)), 0)) })
            let shade = viewport_measure.standard.with { measure in (measure.reading, measure.axis, measure.ambient, measure.aspect) = (.light, packed_float3(normal), ambientFloor, aspect) }
            let measure = selected.measure
            let matches = measure.reading == .light && measure.ambient == ambientFloor && measure.aspect == aspect && selected.lamps == lamps
            let shared = try matches ? SIMD3<Float>(measure.axis.unit(allowingZero: true)) == SIMD3<Float>(ground) : false
            return [
                .transient(.plane(.rg32Float, over: picture.extent), label: "Viewport.Shade") { [selected] light throws(RenderingError) in
                    Pass.plan(try measured(Reading(shade, lamps: lamps), into: light))
                    let lighting = (picture: light, levels: SIMD2(1 - depth, 1 - depth + depth * flat))
                    shared
                        ? [try colors.pass(light, covering: .y, lit: lighting, around: labels, into: picture, resolving: context)]
                        : colored(by: selected, in: colors, lit: lighting, around: labels, into: picture, resolving: context)
                }
            ]
        }
    }
}
