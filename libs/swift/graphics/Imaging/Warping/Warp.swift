internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol WarpRecord: NativeRecord, Sendable {
    static var kind: warp_map_code { get }
    var map: Warp_map { get set }
}

public protocol WarpPicture: WarpRecord { var plane: metal_table_texture { get set } }

public protocol WarpRow: NativeRecord, Sendable { static var kind: warp_map_code { get } }

public struct ImageWarp: FieldFollower, Sendable {
    public struct Map: Sendable {
        fileprivate let kind: warp_map_code
        fileprivate let isFollowing: Bool
        fileprivate let step: @Sendable (FieldConditions, (any MTLDevice)?) throws(RenderingError) -> Step
    }

    public struct Plane: Sendable {
        public struct Frame: Sendable {
            public var picture: any MTLTexture
            public var motion: (any MTLTexture)?

            public init(_ picture: any MTLTexture, motion: (any MTLTexture)? = nil) { (self.picture, self.motion) = (picture, motion) }
        }

        public var content: warp_content
        public var frames: [Frame]
        public var field: motion_field
        public var absent: Float

        public init(_ frames: [Frame], holding content: warp_content = .color, field: motion_field = .init(), absent: Float = 0) {
            (self.content, self.frames, self.field, self.absent) = (content, frames, field, absent)
        }

        public init(_ picture: any MTLTexture, holding content: warp_content = .color, field: motion_field = .init(), absent: Float = 0) {
            self.init([Frame(picture)], holding: content, field: field, absent: absent)
        }
    }

    fileprivate struct Step {
        var bytes: Data
        var reads: [any MTLTexture]
    }

    private struct Encoded {
        let sampling: Warp_sampling
        let moments: Data
        let bytes: [UInt8]
        let reads: [any MTLTexture]

        var argument: Pass.Argument { .bytes(bytes, accesses: reads.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }) }
    }

    public var sampling: Warp_sampling
    public var softened: (any MTLTexture)?
    public var members: [FieldMember<Warp_sampling>]
    private let moments: [[Map]]

    public init(
        _ sampling: Warp_sampling = .init(.cubic), softened: (any MTLTexture)? = nil, members: [FieldMember<Warp_sampling>] = [], maps: (_ seconds: Float) throws(RenderingError) -> [Map]
    ) throws(RenderingError) {
        (self.sampling, self.softened, self.members) = (sampling, softened, members)
        moments = try (0..<max(1, sampling.moments)).map { index throws(RenderingError) in try maps(imaging_warp_moment(sampling, index)) }
        try RenderingError.require(moments.count <= Int(warp_most_moments), .capacity(moments.count, limit: Int(warp_most_moments)))
        let longest = moments.map(\.count).max() ?? 0
        try RenderingError.require(longest <= Int(warp_most_maps), .capacity(longest, limit: Int(warp_most_maps)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MAPS]

extension ImageWarp.Map {
    private init<Record: BitwiseCopyable & Sendable>(
        _ kind: warp_map_code, _ record: Record, _ members: [FieldMember<Record>], rows: Data = Data(), rowCount: Int = 0, reads: [any MTLTexture] = []
    ) throws(RenderingError) {
        try RenderingError.require(rowCount <= Int(warp_most_rows), .capacity(rowCount, limit: Int(warp_most_rows)))
        let authored = AuthoredRecord(record, members)
        self.init(kind: kind, isFollowing: !members.isEmpty) { conditions, device throws(RenderingError) in
            try ImageWarp.followed(authored, by: \Warp_map.fields, behind: rows, reads: reads, under: conditions, on: device)
        }
    }

    private static func stated(_ kind: warp_map_code, share: Float, across: warp_edge, down: warp_edge) -> Warp_map { Warp_map(kind: kind, share: share, across: across, down: down, fields: 0) }

    public init<Record: WarpRecord & BitwiseCopyable>(
        _ record: Record, share: Float = 1, across: warp_edge = .open, down: warp_edge = .open, members: [FieldMember<Record>] = []
    ) throws(RenderingError) {
        var stated = record
        stated.map = Self.stated(Record.kind, share: share, across: across, down: down)
        try self.init(Record.kind, stated, members)
    }

    public init<Row: WarpRow & BitwiseCopyable>(
        _ rows: some Collection<Row>, share: Float = 1, across: warp_edge = .open, down: warp_edge = .open, members: [FieldMember<Warp_rows>] = []
    ) throws(RenderingError) {
        let record = Warp_rows(map: Self.stated(Row.kind, share: share, across: across, down: down), count: UInt32(clamping: rows.count))
        try self.init(Row.kind, record, members, rows: Array(rows).withUnsafeBytes { bytes in unsafe Data(bytes) }, rowCount: rows.count)
    }

    public init<Record: WarpPicture & BitwiseCopyable>(
        _ record: Record, in plane: any MTLTexture, share: Float = 1, across: warp_edge = .open, down: warp_edge = .open, members: [FieldMember<Record>] = []
    ) throws(RenderingError) {
        var stated = Pass.attach(record, [(\.plane, plane)])
        stated.map = Self.stated(Record.kind, share: share, across: across, down: down)
        try self.init(Record.kind, stated, members, reads: [plane])
    }
}

extension Warp_homography: WarpRecord { public static var kind: warp_map_code { .homography } }
extension Warp_lens: WarpRecord { public static var kind: warp_map_code { .lens } }
extension Warp_picture: WarpPicture { public static var kind: warp_map_code { .picture } }
extension Warp_motion: WarpPicture { public static var kind: warp_map_code { .motion } }
extension Warp_polar: WarpRecord { public static var kind: warp_map_code { .polar } }
extension Warp_waves: WarpRecord { public static var kind: warp_map_code { .waves } }
extension Warp_turbulence: WarpRecord { public static var kind: warp_map_code { .turbulence } }
extension Warp_edges: WarpRecord { public static var kind: warp_map_code { .edges } }
extension Warp_ripple: WarpRow { public static var kind: warp_map_code { .ripples } }
extension Warp_pole: WarpRow { public static var kind: warp_map_code { .poles } }
extension Warp_stroke: WarpRow { public static var kind: warp_map_code { .strokes } }
extension Warp_face: WarpRow { public static var kind: warp_map_code { .faces } }

extension Warp_sampling {
    public init(
        _ sampling: metal_sampling_code, across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp, taps: UInt32 = 64, shutter: imaging_shutter = .init(), moments: UInt32 = 1,
        time: Float = 0
    ) {
        self.init()
        (self.sampling, self.reach, self.overshoot, self.across, self.down) = (sampling, 3, 0.75, across, down)
        (self.share, self.axis, self.fringe_power) = (1, SIMD2(0.5, 0.5), 2)
        (self.taps, self.shutter, self.moments, self.frames, self.time) = (taps, shutter, moments, 1, time)
    }
}

extension Warp_picture {
    public init(
        _ reading: warp_reading, gain: metal_packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: metal_sampling_code = .linear, carried: Float = 0, shift: SIMD2<Float> = .zero
    ) { self.init(map: .init(), reading: reading, plane: .init(handle: 0), gain: gain, farthest: farthest, sampling: sampling, reach: 3, carried: carried, shift: shift, reserved: 0) }

    public static func refraction(depth: SIMD2<Float>, refractiveIndex: Float = 1.5, carried: Float = 0) -> Self {
        let ways = depth * (1 - 1 / refractiveIndex)
        return Self(.slopes, gain: .init(rows: (SIMD4(ways.x, 0, 0, 0), SIMD4(0, ways.y, 0, 0), .zero, SIMD4(0, 0, 0, 1))), carried: carried)
    }
}

extension Sample_region { fileprivate var size: SIMD2<Float> { SIMD2(Float(right - left), Float(bottom - top)) } }

extension metal_packed_float4x4 { public static var identity: Self { Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) } }

// --- [ENCODING]

extension ImageWarp {
    private static func padded(_ data: Data) -> Data { data + Data(count: RecordArena.aligned(data.count) - data.count) }

    private static func stepped(_ body: Data) -> Data {
        let header = metal_step_header(stride: UInt32(MemoryLayout<metal_step_header>.stride + body.count), reserved: (0, 0, 0))
        return withUnsafeBytes(of: header) { header in unsafe Data(header) } + body
    }

    fileprivate static func followed<Record>(
        _ record: AuthoredRecord, by member: KeyPath<Record, UInt32>, behind rows: Data, reads: [any MTLTexture], under conditions: FieldConditions, on device: (any MTLDevice)?
    ) throws(RenderingError) -> Step {
        let lowered = try Result { () throws(FieldRefusal) in try record.lowered(under: conditions) }.mapError { refusal in RenderingError(refusal) }.get()
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let pictures =
            try device.map { device throws(RenderingError) in
                try lowered.pictures.map { picture throws(RenderingError) in try picture.texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) } }
            } ?? []
        var body = padded(lowered.bytes) + padded(rows)
        switch (lowered.chain.isEmpty, MemoryLayout<Record>.offset(of: member)) {
        case (false, let place?):
            withUnsafeBytes(of: UInt32(body.count)) { offset in unsafe body.replaceSubrange(place..<(place + offset.count), with: offset) }
            let handles = pictures.map(\.gpuResourceID).withUnsafeBytes { handles in unsafe Data(handles) }
            body += padded(lowered.chain + handles)
        default: ()
        }
        return Step(bytes: body, reads: reads + pictures)
    }

    private func encoded(over source: SIMD2<Int>, into result: SIMD2<Int>? = nil, frames: Int = 1, on device: (any MTLDevice)?) throws(RenderingError) -> Encoded {
        var stated = Pass.attach(sampling, [(\.softened, softened)])
        (stated.moments, stated.frames, stated.fields) = (UInt32(moments.count), UInt32(frames), 0)
        let region = sampling.region.right > sampling.region.left ? sampling.region : Sample_region(left: 0, top: 0, right: Int32(clamping: source.x), bottom: Int32(clamping: source.y))
        stated.region = region
        stated.whole = result.map { result in metal_grid_origin(x: UInt32(clamping: result.x), y: UInt32(clamping: result.y)) } ?? sampling.whole
        let extent = region.size
        func conditions(_ seconds: Float) -> FieldConditions { FieldConditions(extent: extent / extent.min(), time: Double(sampling.time + seconds)) }
        let chains = try moments.enumerated().map { index, maps throws(RenderingError) -> Step in
            let seen = conditions(imaging_warp_moment(stated, UInt32(index)))
            let steps = try maps.map { map throws(RenderingError) in try map.step(seen, device) }
            return Step(bytes: Self.stepped(steps.reduce(into: Data()) { chain, step in chain += Self.stepped(step.bytes) }), reads: steps.flatMap(\.reads))
        }
        let joined = chains.reduce(into: Data()) { bytes, chain in bytes += chain.bytes }
        let head = try Self.followed(AuthoredRecord(stated, members), by: \Warp_sampling.fields, behind: joined, reads: softened.map { [$0] } ?? [], under: conditions(0), on: device)
        return Encoded(sampling: stated, moments: joined, bytes: Array(head.bytes), reads: head.reads + chains.flatMap(\.reads))
    }

    private var constants: [Int: FunctionConstantValue] {
        let kinds = moments.joined().reduce(UInt32.zero) { kinds, map in
            let kind: UInt32 = 1 << map.kind.rawValue
            return kinds | kind
        }
        let isFollowing = !members.isEmpty || moments.joined().contains(where: \.isFollowing)
        return [Int(warp_constant_kinds): .uint32(kinds), Int(warp_constant_followed): .bool(isFollowing)]
    }

    // --- [PICTURES]

    public func passes(of planes: [Plane], into targets: [any MTLTexture]) throws(RenderingError) -> [Pass] {
        let most = Int(warp_most_planes)
        try RenderingError.require((1...most).contains(planes.count), .capacity(planes.count, limit: most))
        let count = planes[0].frames.count
        let isEven = planes.allSatisfy { plane in plane.frames.count == count }
        try RenderingError.require(isEven && planes.count == targets.count && (1...Int(warp_most_frames)).contains(count), .requiredInput)
        let (source, target) = (planes[0].frames[0].picture, targets[0])
        let encoded = try encoded(over: SIMD2(source.width, source.height), frames: count, on: target.device)
        let frames = planes.flatMap { plane in
            plane.frames.map { frame in
                Pass.attach(Warp_frame(picture: .init(), motion: .init(), field: plane.field, absent: plane.absent, reserved: 0), [(\.picture, frame.picture), (\.motion, frame.motion)])
            }
        }
        let pictures = planes.flatMap { plane in plane.frames.flatMap { frame in [frame.picture, frame.motion].compactMap(\.self) } }
        _ = try targets.map { output throws(RenderingError) in try ImageGPU.match(Array(targets.prefix(1)).filter { $0 !== output }, output, sampling: encoded.reads + pictures) }
        let contents = planes.enumerated().reduce(UInt32.zero) { held, plane in
            let content: UInt32 = plane.element.content.rawValue << UInt32(4 * plane.offset)
            return held | content
        }
        var constants = constants
        constants[Int(warp_constant_contents)] = .uint32(contents)
        let filled: [(any MTLTexture)?] = (0..<most).map { place in targets.indices.contains(place) ? targets[place] : nil }
        let bindings: [Pass.Binding: Pass.Argument] = [
            .texture(0): .textures(filled), .buffer(0): encoded.argument,
            .buffer(1): .array(frames, accesses: pictures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) })
        ]
        let reads = Double(planes.count * max(1, Int(sampling.taps)) + 5 * moments.joined().count)
        let grid = Pass.Grid.threads(MTLSize(width: target.width, height: target.height, depth: 1))
        return [Pass("imaging_warp", bindings: bindings, library: .imaging, constants: constants, grid: grid, cut: .y, weight: reads)]
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { try passes(of: [Plane(source)], into: [target]) }

    // --- [PLACES]

    public func places(in source: SIMD2<Int>, moment: Int = 0, parting: Float = 0, isExchanged: Bool = false, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let holdsPlaces = [MTLPixelFormat.rgba16Float, .rgba32Float].contains(target.pixelFormat)
        try RenderingError.require(holdsPlaces && moments.indices.contains(moment) && source.min() > 0, .parameters)
        let encoded = try encoded(over: source, on: target.device)
        try RenderingError.requireDisjoint(encoded.reads, from: target)
        let placement = Warp_placement(moment: UInt32(moment), exchanged: isExchanged ? 1 : 0, parting: parting)
        return Pass("imaging_warp_places", bindings: Pass.bindings([target], buffers: [encoded.argument, .value(placement)]), library: .imaging, constants: constants)
    }

    public func regions(of result: SIMD2<Int>, in source: SIMD2<Int>, tile: Int, cuts: Int = 8, into places: any MTLTexture, delays: (any MTLTexture)? = nil) throws(RenderingError) -> Pass {
        try RenderingError.require(result.min() > 0 && source.min() > 0 && tile > 0 && (1...Int(warp_most_cuts)).contains(cuts), .parameters)
        let (columns, rows) = ((result.x - 1) / tile + 1, (result.y - 1) / tile + 1)
        try RenderingError.require(places.width == columns && places.height == rows, .matchingExtent)
        let encoded = try encoded(over: source, into: result, on: places.device)
        try RenderingError.requireDisjoint(encoded.reads, from: places)
        let regions = Pass.Argument.value(Warp_regions(tile: UInt32(tile), cuts: UInt32(cuts)))
        return Pass("imaging_warp_regions", bindings: Pass.bindings([places, delays], buffers: [encoded.argument, regions]), library: .imaging, constants: constants)
    }

    public func reach(of part: Warp_box? = nil, in source: SIMD2<Int>) throws(RenderingError) -> Warp_reach {
        let encoded = try encoded(over: source, on: nil)
        let extent = encoded.sampling.region.size
        return withUnsafePointer(to: encoded.sampling) { sampling in
            unsafe encoded.moments.withUnsafeBytes { bytes in unsafe imaging_warp_reach(sampling, bytes.baseAddress.unsafelyUnwrapped, bytes.count, extent, part ?? Warp_box(low: .zero, high: extent)) }
        }
    }
}

// --- [STROKES]

extension Collection<Warp_stroke> {
    fileprivate func brushed<Value>(over picture: SIMD2<Int>, kept: Float = 0, _ run: (UnsafePointer<Warp_brushing>) -> Value) -> Value {
        let work = Warp_brushwork(width: UInt32(clamping: picture.x), height: UInt32(clamping: picture.y), count: UInt32(clamping: count), kept: kept)
        return Array(self).withUnsafeBufferPointer { strokes in unsafe withUnsafePointer(to: Warp_brushing(work: work, strokes: strokes.baseAddress)) { brushing in unsafe run(brushing) } }
    }

    public func detail(over picture: SIMD2<Int>) -> Float { unsafe brushed(over: picture) { brushing in unsafe imaging_warp_strokes_detail(brushing) } }

    public func farthest(over picture: SIMD2<Int>) -> SIMD2<Float> { unsafe brushed(over: picture) { brushing in unsafe imaging_warp_strokes_farthest(brushing) } }
}

extension Pass.Plan {
    public static func strokes(
        _ strokes: some Collection<Warp_stroke> & Sendable, over picture: SIMD2<Int>, onto earlier: (any MTLTexture)? = nil, kept: Float = 1, sparing shield: (any MTLTexture)? = nil,
        into offsets: any MTLTexture, freezing frozen: (any MTLTexture)? = nil
    ) -> Self {
        let reading: [warp_strokes_role: Resource?] = [.earlier: earlier.map { .texture($0) }, .shield: shield.map { .texture($0) }]
        let writing: [warp_strokes_role: Resource?] = [.offsets: .texture(offsets), .frozen: frozen.map { .texture($0) }]
        return Self(size: SIMD2(offsets.width, offsets.height), reading: reading, writing: writing.compactMapValues(\.self), library: .imaging) { request, storage, size, refusal in
            unsafe strokes.brushed(over: picture, kept: earlier == nil ? 0 : kept) { brushing in unsafe imaging_warp_strokes_plan(brushing, request, storage, size, refusal) }
        }
    }
}
