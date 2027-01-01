internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialSampler: Sendable {
    @MemberwiseInit(.public) public struct Points: @unsafe LibraryRecord, Sendable {
        public var places: any MTLTexture
        public var steps: any MTLTexture
        public var slots: (any MTLTexture)? = nil
        public var objects: [material_sampled_object] = []
        public var spacing: Float = 1
        public var contents: UInt64 = 0

        @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> material_points {
            try unsafe material_points(
                places: library.unretained(places), steps: library.unretained(steps), slots: slots.map(library.unretained), objects: arena.buffer(objects), object_count: objects.count,
                spacing: spacing, reserved: 0, contents: contents)
        }
    }

    private let library: MaterialLibrary
    private let handle: material_sampler
    private let turns = AsyncLock()

    public init(
        _ program: MaterialProgram, over domain: MaterialProgram.Domain, as instance: MaterialBake.Instance? = nil, in environment: MaterialProgram.Environment? = nil, bytes: UInt64 = 0,
        pace: scheduling_pace = scheduling_pace.shared
    ) throws(RenderingError) {
        library = program.library
        unsafe handle = try program.forming(over: domain, as: instance, in: environment) { given, grid, surroundings, sampler, error in
            unsafe program.library.runtime.sampler_create(program.handle, given, grid, surroundings, bytes, pace, sampler, error)
        }
    }

    deinit {
        unsafe library.runtime.sampler_destroy(handle)
        extendLifetime(library)
    }

    public var stages: [material_sampled_stage] { get async throws(RenderingError) { try await turns.withLock { () throws(RenderingError) in sampledStages() } } }

    private func sampledStages() -> [material_sampled_stage] {
        defer { extendLifetime(self) }
        var stages: UnsafePointer<material_sampled_stage>?
        let count = unsafe library.runtime.sampler_stages_read(handle, &stages)
        return unsafe Array(UnsafeBufferPointer(start: stages, count: count))
    }

    @concurrent public func edit(to program: MaterialProgram, as instance: MaterialBake.Instance? = nil, in environment: MaterialProgram.Environment? = nil) async throws(RenderingError) {
        try library.require(program.library)
        try await turns.withLock { () throws(RenderingError) in
            defer { extendLifetime(self) }
            try program.lending(as: instance, in: environment) { _, given, surroundings throws(RenderingError) in
                try unsafe library.settled { error in unsafe library.runtime.sampler_edit(handle, program.handle, given, surroundings, error) }
            }
        }
    }

    @discardableResult @concurrent public func write(
        _ points: Points, to planes: [MaterialBake.Plane] = [], rows: (any MTLTexture)? = nil, rowMask: UInt64 = MaterialMaps.allRows, measuring: Bool = true, averaging: Bool = true,
        progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> (measure: material_measure?, mean: material_texel?, stages: [material_sampled_stage]) {
        try await turns.reporting(progress) { report async throws(RenderingError) in
            let arena = RecordArena()
            defer { extendLifetime((self, points, planes, rows, arena)) }
            var seen = try unsafe points.record(in: library, arena: arena)
            let (outputs, texels) = try unsafe (arena.lowered(planes, in: library), rows.map(library.resident))
            let (measure, mean) = unsafe (arena.list(measuring ? material_measure() : nil), arena.list(averaging ? material_texel() : nil))
            try await library.advance(reporting: report) { parts, cancelled, share, error in
                unsafe library.runtime.sampler_write(handle, &seen, outputs.first, outputs.count, texels, rows == nil ? 0 : rowMask, parts, cancelled, share, measure, mean, error)
            }
            return unsafe (measure?.pointee, mean?.pointee, sampledStages())
        }
    }
}
