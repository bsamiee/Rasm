internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialSampler: Sendable {
    @MemberwiseInit(.public) public struct Points: Sendable {
        public var places: any MTLTexture
        public var steps: any MTLTexture
        public var slots: (any MTLTexture)? = nil
        public var objects: [material_sampled_object] = []
        public var spacing: Float = 1
        public var contents: UInt64 = 0

        @unsafe fileprivate func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> UnsafePointer<material_points> {
            let points = try unsafe material_points(
                places: library.opaque(places), steps: library.opaque(steps), slots: slots.map(library.opaque), objects: arena.buffer(objects), object_count: objects.count, spacing: spacing,
                reserved: 0, contents: contents)
            return unsafe arena.copy(CollectionOfOne(points))
        }
    }

    public struct Findings: Sendable {
        public fileprivate(set) var measure = material_measure()
        public fileprivate(set) var mean = material_texel()
    }

    private let library: MaterialLibrary
    private let handle: material_sampler
    private let turns = AsyncLock()

    public init(
        _ program: MaterialProgram, over domain: MaterialProgram.Domain, as instance: MaterialBake.Instance? = nil, in environment: MaterialProgram.Environment? = nil, bytes: UInt64 = 0,
        pace: scheduling_pace = scheduling_pace_shared
    ) throws(RenderingError) {
        let library = program.library
        let arena = RecordArena()
        defer { withExtendedLifetime((program, domain, instance, environment, arena)) {} }
        let given = try unsafe arena.stored(instance.map { instance throws(RenderingError) in try unsafe instance.record(in: library, arena: arena) })
        let surroundings = try unsafe arena.stored(environment.map { environment throws(RenderingError) in try unsafe environment.record(in: library, arena: arena) })
        let grid = try unsafe arena.copy(CollectionOfOne(domain.record(in: library, arena: arena)))
        self.library = library
        unsafe handle = try library.runtime.made { sampler, error in unsafe library.runtime.sampler_create(program.handle, given, grid, surroundings, bytes, pace, sampler, error) }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.sampler_destroy(handle) } }

    // --- [FORMING]

    @concurrent public func edit(
        to program: MaterialProgram, as instance: MaterialBake.Instance? = nil, in environment: MaterialProgram.Environment? = nil
    ) async throws(RenderingError) {
        try library.require(program.library)
        try await turns.withLock { () throws(RenderingError) in
            let arena = RecordArena()
            defer { withExtendedLifetime((self, program, instance, environment, arena)) {} }
            let given = try unsafe arena.stored(instance.map { instance throws(RenderingError) in try unsafe instance.record(in: library, arena: arena) })
            let surroundings = try unsafe arena.stored(environment.map { environment throws(RenderingError) in try unsafe environment.record(in: library, arena: arena) })
            try unsafe library.runtime.settled { error in unsafe library.runtime.sampler_edit(handle, program.handle, given, surroundings, error) }
        }
    }

    @discardableResult @concurrent public func write(
        _ points: Points, to planes: [MaterialBake.Plane] = [], rows: (any MTLTexture)? = nil, rowMask: UInt64 = MaterialMaps.allRows, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> Findings {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, points, planes, rows, arena)) {} }
        let seen = try unsafe points.record(in: library, arena: arena)
        let stated = try unsafe planes.map { plane throws(RenderingError) in try unsafe plane.record(in: library, arena: arena) }
        let (outputs, texels) = try unsafe (arena.buffer(stated), rows.map(library.opaque))
        var findings = Findings()
        try await turns.advance(reporting: progress) { parts, cancelled, share throws(RenderingError) in
            try unsafe library.runtime.settled { error in
                unsafe library.runtime.sampler_write(
                    handle, seen, outputs, stated.count, texels, rows == nil ? 0 : rowMask, parts, cancelled, share, &findings.measure, &findings.mean, error)
            }
        }
        return findings
    }

    public var stages: [material_sampled_stage] {
        get async throws(RenderingError) {
            try await turns.withLock { () throws(RenderingError) in
                var stages: UnsafePointer<material_sampled_stage>?
                let count = unsafe library.runtime.sampler_stages_read(handle, &stages)
                return unsafe Array(UnsafeBufferPointer(start: stages, count: count))
            }
        }
    }
}
