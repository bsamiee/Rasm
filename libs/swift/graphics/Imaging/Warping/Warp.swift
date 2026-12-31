internal import Encoding
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol WarpRecord: NativeRecord, Sendable {
    static var kind: imaging_warp_map_kind { get }
    var map: imaging_warp_map { get set }
}

public protocol WarpPicture: WarpRecord { var plane: shading_texture_table { get set } }

public protocol WarpRow: NativeRecord, Sendable { static var kind: imaging_warp_map_kind { get } }

public struct ImageWarp: FieldFollower, Sendable {
    public struct Map: Sendable { fileprivate let step: @Sendable (FieldConditions, (FieldPicture) throws(RenderingError) -> (any MTLTexture)?) throws(RenderingError) -> Step }

    public struct Plane: Sendable {
        public struct Frame: Sendable {
            public var picture: any MTLTexture
            public var motion: (any MTLTexture)?

            public init(_ picture: any MTLTexture, motion: (any MTLTexture)? = nil) { (self.picture, self.motion) = (picture, motion) }
        }

        public var content: imaging_warp_content
        public var frames: [Frame]
        public var field: shading_motion_field
        public var absent: Float

        public init(_ frames: [Frame], holding content: imaging_warp_content = .color, field: shading_motion_field = .init(), absent: Float = 0) {
            (self.content, self.frames, self.field, self.absent) = (content, frames, field, absent)
        }

        public init(_ picture: any MTLTexture, holding content: imaging_warp_content = .color, field: shading_motion_field = .init(), absent: Float = 0) {
            self.init([Frame(picture)], holding: content, field: field, absent: absent)
        }
    }

    fileprivate struct Step {
        let bytes: Data
        let reads: [any MTLTexture]

        static func joining(_ steps: [Step]) throws(RenderingError) -> Self {
            let limit = Int(UInt32.max) - MemoryLayout<parameter_step>.stride
            var bytes = Data()
            try steps.forEach { step throws(RenderingError) in
                try RenderingError.require(step.bytes.count <= limit, .capacity(step.bytes.count, limit: limit))
                let header = parameter_step(stride: UInt32(MemoryLayout<parameter_step>.stride + step.bytes.count), reserved: (0, 0, 0))
                withUnsafeBytes(of: header) { header in unsafe bytes.append(contentsOf: header) }
                bytes.append(step.bytes)
            }
            return Self(bytes: bytes, reads: steps.flatMap(\.reads))
        }
    }

    private struct Encoded {
        let sampling: imaging_warp_sampling
        let moments: Data
        let reads: [any MTLTexture]
    }

    public let sampling: imaging_warp_sampling
    public var softened: (any MTLTexture)?
    public var members: [FieldMember<imaging_warp_sampling>]
    private let moments: [[Map]]

    public init(
        _ sampling: imaging_warp_sampling = .init(.cubic), softened: (any MTLTexture)? = nil, members: [FieldMember<imaging_warp_sampling>] = [],
        maps: (_ seconds: Float) throws(RenderingError) -> [Map]
    ) throws(RenderingError) {
        let isStated = (1...UInt32(imaging_warp_most_moments)).contains(sampling.moments) && (1...UInt32(imaging_warp_most_taps)).contains(sampling.taps)
        try RenderingError.require(isStated && sampling.frames > 0 && sampling.frames <= UInt32(imaging_warp_most_frames), .parameters)
        (self.sampling, self.softened, self.members) = (sampling, softened, members)
        moments = try (0..<sampling.moments).map { index throws(RenderingError) in try maps(imaging_warp_moment(sampling, index)) }
    }
}

extension ImageWarp {
    public func plan(
        of planes: [Plane] = [], in source: SIMD2<Int>? = nil, size: SIMD2<Int>? = nil, into targets: [any MTLTexture] = [], places: (any MTLTexture)? = nil,
        placement: imaging_warp_placement = .init(), regions: (any MTLTexture)? = nil, delays: (any MTLTexture)? = nil, tiles: imaging_warp_regions = .init(),
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let count = planes.first?.frames.count ?? 1
        let isEven = planes.allSatisfy { plane in plane.frames.count == count }
        try RenderingError.require(isEven && count > 0, .requiredInput)
        try RenderingError.require(planes.count <= Int(imaging_warp_most_planes), .capacity(planes.count, limit: Int(imaging_warp_most_planes)))
        let extent: SIMD2<Int> =
            switch (source, planes.first?.frames.first?.picture) {
            case (let source?, _): source
            case (nil, let picture?): picture.extent
            case (nil, nil): throw .unmet(.requiredInput)
            }
        let writing = try imaging_warp_role.plane.resources(following: targets, beside: [.places: places, .regions: regions, .delays: delays], limit: Int(imaging_warp_most_planes))
        let outputs: [(any MTLTexture)?] = [targets.first, places, regions, delays, planes.first?.frames.first?.picture]
        let device = outputs.lazy.compactMap(\.self).first?.device
        let encoded = try encoded(over: extent, frames: count) { picture throws(RenderingError) in try picture.texture(on: RenderingError.require(device, or: .unmet(.requiredInput)), made: made) }
        let frames = planes.flatMap { plane in
            plane.frames.map { frame in
                Pass.attach(imaging_warp_frame(picture: .init(), motion: .init(), field: plane.field, absent: plane.absent, reserved: 0), [(\.picture, frame.picture), (\.motion, frame.motion)])
            }
        }
        let pictures = planes.flatMap { plane in plane.frames.flatMap { frame in [frame.picture, frame.motion].compactMap(\.self) } }
        return unsafe Pass.Plan(imaging_warp_plan, size: size, writing: writing, library: .imaging, reaching: encoded.reads + pictures) { arena in
            unsafe imaging_warp(
                sampling: encoded.sampling, moments: arena.copy(encoded.moments), bytes: encoded.moments.count, frames: arena.list(frames), frame_count: frames.count,
                contents: arena.list(planes.map(\.content)), plane_count: planes.count, placement: placement, regions: tiles)
        }
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [.plan(try plan(of: [Plane(source)], into: [target]))] }

    public func reach(of part: imaging_warp_box? = nil, in source: SIMD2<Int>) throws(RenderingError) -> imaging_warp_bounds {
        let encoded = try encoded(over: source, frames: Int(sampling.frames)) { _ in nil }
        let extent = encoded.sampling.region.size
        return withUnsafePointer(to: encoded.sampling) { sampling in unsafe imaging_warp_reach(sampling, encoded.moments.bytes, extent, part ?? imaging_warp_box(low: .zero, high: extent)) }
    }

    fileprivate static func followed<Record>(
        _ record: AuthoredRecord, by member: KeyPath<Record, UInt32>, behind rows: Data, reads: [any MTLTexture], under conditions: FieldConditions,
        resolving resolve: (FieldPicture) throws(RenderingError) -> (any MTLTexture)?
    ) throws(RenderingError) -> Step {
        let lowered = try record.lowered(under: conditions)
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in
            try RenderingError.require(picture.region == nil, .region)
            return try resolve(picture)
        }.compactMap(\.self)
        var body = lowered.bytes
        body.count = RecordArena.aligned(body.count)
        body.append(rows)
        body.count = RecordArena.aligned(body.count)
        let place = try RenderingError.require(MemoryLayout<Record>.place(of: member), or: .unmet(.parameters))
        let offset = lowered.chain.isEmpty ? nil : UInt32(exactly: body.count)
        try RenderingError.require(lowered.chain.isEmpty || offset != nil, .parameters)
        let bytes = offset.map { start in
            body.store(start, at: place)
            body.append(lowered.chain)
            pictures.map(\.gpuResourceID).withUnsafeBytes { handles in unsafe body.append(contentsOf: handles) }
            body.count += (lowered.pictures.count - pictures.count) * MemoryLayout<MTLResourceID>.stride
            body.count = RecordArena.aligned(body.count)
            return body
        }
        return Step(bytes: bytes ?? body, reads: reads + pictures)
    }

    private func encoded(over source: SIMD2<Int>, frames: Int, resolving resolve: (FieldPicture) throws(RenderingError) -> (any MTLTexture)?) throws(RenderingError) -> Encoded {
        var stated = Pass.attach(sampling, [(\.softened, softened)])
        let maps = moments.lazy.map(\.count).max() ?? 0
        try RenderingError.require(frames <= Int(imaging_warp_most_frames), .capacity(frames, limit: Int(imaging_warp_most_frames)))
        try RenderingError.require(maps <= Int(imaging_warp_most_maps), .capacity(maps, limit: Int(imaging_warp_most_maps)))
        try RenderingError.require(source.min() > 0 && source.max() <= Int(Int32.max) && frames > 0, .parameters)
        (stated.moments, stated.frames, stated.fields) = (UInt32(moments.count), UInt32(frames), 0)
        let isPart = sampling.region.right > sampling.region.left
        stated.region = isPart ? sampling.region : shading_sample_region(left: 0, top: 0, right: Int32(source.x), bottom: Int32(source.y))
        let extent = stated.region.size
        try RenderingError.require(extent.min() > 0, .region)
        func conditions(_ seconds: Float) -> FieldConditions { FieldConditions(extent: extent / extent.min(), time: Double(sampling.time + seconds)) }
        let chains = try Step.joining(
            moments.enumerated().map { index, maps throws(RenderingError) -> Step in
                let seen = conditions(imaging_warp_moment(stated, UInt32(index)))
                return try Step.joining(maps.map { map throws(RenderingError) in try map.step(seen, resolve) })
            })
        let head = try Self.followed(
            AuthoredRecord(stated, members), by: \imaging_warp_sampling.fields, behind: chains.bytes, reads: [softened].compactMap(\.self), under: conditions(0), resolving: resolve)
        return Encoded(
            sampling: unsafe head.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: imaging_warp_sampling.self) },
            moments: head.bytes.dropFirst(MemoryLayout<imaging_warp_sampling>.stride), reads: head.reads + chains.reads)
    }
}

extension ImageWarp.Map {
    public init<Record: WarpRecord & BitwiseCopyable>(_ record: Record, share: Float = 1, across: imaging_warp_edge = .open, down: imaging_warp_edge = .open, members: [FieldMember<Record>] = []) {
        var stated = record
        stated.map = Self.stated(Record.kind, share: share, across: across, down: down)
        self.init(stated, members)
    }

    public init<Row: WarpRow & BitwiseCopyable>(
        _ rows: some Collection<Row>, share: Float = 1, across: imaging_warp_edge = .open, down: imaging_warp_edge = .open, members: [FieldMember<imaging_warp_rows>] = []
    ) {
        let count = rows.count
        let record = imaging_warp_rows(map: Self.stated(Row.kind, share: share, across: across, down: down), count: UInt32(exactly: count) ?? 0)
        let authored = AuthoredRecord(record, members)
        let held = count > Int(imaging_warp_most_rows) ? RecordRows() : RecordRows(Array(rows), storage: Row.storage)
        self.init { conditions, resolve throws(RenderingError) in
            try RenderingError.require(count <= Int(imaging_warp_most_rows), .capacity(count, limit: Int(imaging_warp_most_rows)))
            try RenderingError.require(none: held.refusals)
            return try ImageWarp.followed(authored, by: \imaging_warp_rows.map.fields, behind: held.bytes, reads: [], under: conditions, resolving: resolve)
        }
    }

    public init<Record: WarpPicture & BitwiseCopyable>(
        _ record: Record, in plane: any MTLTexture, share: Float = 1, across: imaging_warp_edge = .open, down: imaging_warp_edge = .open, members: [FieldMember<Record>] = []
    ) {
        var stated = Pass.attach(record, [(\.plane, plane)])
        stated.map = Self.stated(Record.kind, share: share, across: across, down: down)
        self.init(stated, members, reads: [plane])
    }

    private init<Record: BitwiseCopyable & Sendable>(_ record: Record, _ members: [FieldMember<Record>], reads: [any MTLTexture] = []) {
        let authored = AuthoredRecord(record, members)
        self.init { conditions, resolve throws(RenderingError) in try ImageWarp.followed(authored, by: \imaging_warp_map.fields, behind: Data(), reads: reads, under: conditions, resolving: resolve) }
    }

    private static func stated(_ kind: imaging_warp_map_kind, share: Float, across: imaging_warp_edge, down: imaging_warp_edge) -> imaging_warp_map {
        imaging_warp_map(kind: kind, share: share, across: across, down: down, fields: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFORMANCES]

extension imaging_warp_edges: WarpRecord { public static var kind: imaging_warp_map_kind { .edges } }
extension imaging_warp_homography: WarpRecord { public static var kind: imaging_warp_map_kind { .homography } }
extension imaging_warp_lens: WarpRecord { public static var kind: imaging_warp_map_kind { .lens } }
extension imaging_warp_polar: WarpRecord { public static var kind: imaging_warp_map_kind { .polar } }
extension imaging_warp_turbulence: WarpRecord { public static var kind: imaging_warp_map_kind { .turbulence } }
extension imaging_warp_waves: WarpRecord { public static var kind: imaging_warp_map_kind { .waves } }

extension imaging_warp_motion: WarpPicture { public static var kind: imaging_warp_map_kind { .motion } }
extension imaging_warp_picture: WarpPicture { public static var kind: imaging_warp_map_kind { .picture } }

extension imaging_warp_face: WarpRow { public static var kind: imaging_warp_map_kind { .faces } }
extension imaging_warp_pole: WarpRow { public static var kind: imaging_warp_map_kind { .poles } }
extension imaging_warp_ripple: WarpRow { public static var kind: imaging_warp_map_kind { .ripples } }
extension imaging_warp_stroke: WarpRow { public static var kind: imaging_warp_map_kind { .strokes } }

// --- [RECORDS]

extension imaging_warp_sampling {
    public init(
        _ sampling: shading_texture_filter, across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp, taps: UInt32 = 64, shutter: imaging_shutter = .init(), moments: UInt32 = 1,
        time: Float = 0
    ) {
        self.init()
        (self.sampling, self.reach, self.overshoot, self.across, self.down) = (sampling, 3, 0.75, across, down)
        (self.share, self.axis, self.fringe_power) = (1, SIMD2(0.5, 0.5), 2)
        (self.taps, self.shutter, self.moments, self.frames, self.time) = (taps, shutter, moments, 1, time)
    }
}

extension imaging_warp_picture {
    public init(
        _ reading: imaging_warp_reading, gain: packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: shading_texture_filter = .linear, carried: Float = 0, shift: SIMD2<Float> = .zero
    ) { self.init(map: .init(), reading: reading, plane: .init(handle: 0), gain: gain, farthest: farthest, sampling: sampling, reach: 3, carried: carried, shift: shift, reserved: 0) }

    public static func refraction(depth: SIMD2<Float>, refractiveIndex: Float = 1.5, carried: Float = 0) -> Self {
        let ways = depth * (1 - 1 / refractiveIndex)
        return Self(.slopes, gain: .moving(by: ways), carried: carried)
    }
}

extension packed_float4x4 {
    public static var identity: Self { Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) }

    public static func moving(by ways: SIMD2<Float>) -> Self { Self(rows: (SIMD4(ways.x, 0, 0, 0), SIMD4(0, ways.y, 0, 0), .zero, SIMD4(0, 0, 0, 1))) }
}

extension shading_sample_region { fileprivate var size: SIMD2<Float> { SIMD2(Float(Int64(right) - Int64(left)), Float(Int64(bottom) - Int64(top))) } }

// --- [STROKES]

extension Collection<imaging_warp_stroke> {
    public func detail(over picture: SIMD2<Int>) -> Float { unsafe brushed(over: picture) { brushing in unsafe imaging_warp_strokes_detail(brushing) } }
    public func farthest(over picture: SIMD2<Int>) -> SIMD2<Float> { unsafe brushed(over: picture) { brushing in unsafe imaging_warp_strokes_farthest(brushing) } }

    fileprivate func brushed<Value>(over picture: SIMD2<Int>, kept: Float = 0, _ run: (UnsafePointer<imaging_warp_brushing>) -> Value) -> Value {
        let work = imaging_warp_brushwork(width: UInt32(clamping: picture.x), height: UInt32(clamping: picture.y), count: UInt32(clamping: count), kept: kept)
        func brush(_ strokes: UnsafeBufferPointer<imaging_warp_stroke>) -> Value {
            unsafe withUnsafePointer(to: imaging_warp_brushing(work: work, strokes: strokes.baseAddress)) { brushing in unsafe run(brushing) }
        }
        return withContiguousStorageIfAvailable(brush) ?? Array(self).withUnsafeBufferPointer(brush)
    }
}

extension Pass.Plan {
    public static func strokes(
        _ strokes: some Collection<imaging_warp_stroke> & Sendable, over picture: SIMD2<Int>, onto earlier: (any MTLTexture)? = nil, kept: Float = 1, sparing shield: (any MTLTexture)? = nil,
        into offsets: any MTLTexture, freezing frozen: (any MTLTexture)? = nil
    ) -> Self {
        let reading = [imaging_warp_strokes_role.earlier: earlier, .shield: shield].resources
        let writing = [imaging_warp_strokes_role.offsets: offsets, .frozen: frozen].resources
        let strokes = Array(strokes)
        return Self(reading: reading, writing: writing, library: .imaging) { request, storage, size, refusal in
            unsafe strokes.brushed(over: picture, kept: earlier == nil ? 0 : kept) { brushing in unsafe imaging_warp_strokes_plan(brushing, request, storage, size, refusal) }
        }
    }
}
