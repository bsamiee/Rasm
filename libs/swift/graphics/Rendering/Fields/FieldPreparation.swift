internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
internal import ParametersLayout
public import ShadingLayout
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FieldBox: Equatable, Sendable {
    public var corner: SIMD3<Float> = .zero
    public var across: SIMD3<Float>
    public var down: SIMD3<Float>
    public var inward: SIMD3<Float> = .zero
    public var period: SIMD2<Float> = .zero

    public init(_ size: SIMD3<Float>, at corner: SIMD3<Float> = .zero) { self.init(corner: corner, across: SIMD3(size.x, 0, 0), down: SIMD3(0, size.y, 0), inward: SIMD3(0, 0, size.z)) }
    public init(_ size: SIMD2<Float>, at corner: SIMD2<Float> = .zero) { self.init(SIMD3(size, 0), at: SIMD3(corner, 0)) }

    public var extent: SIMD2<Float> { SIMD2(simd_length(across), simd_length(down)) }

    fileprivate func grid(of cells: SIMD3<Int>, extent: SIMD2<Float>, time: Double, shutter: Double) -> field_grid {
        let steps = (across / Float(cells.x), down / Float(cells.y), inward / Float(cells.z))
        let middle = corner + 0.5 * (steps.0 + steps.1 + steps.2)
        let size = self.extent
        let repeats = period / simd_max(size, SIMD2(repeating: .leastNormalMagnitude))
        let (start, way) = extent == size ? (SIMD2(corner.x, corner.y), SIMD2(across.x, across.y)) : (.zero, .zero)
        let (right, below): (packed_float3, packed_float3) = (packed_float3(across * repeats.x), packed_float3(down * repeats.y))
        let open = Float(max(0, shutter))
        return field_grid(
            origin: packed_float3(middle), across: packed_float3(steps.0), down: packed_float3(steps.1), inward: packed_float3(steps.2), extent: extent, corner: start, along: way, right: right,
            below: below, stretch: 1, time: Float(time), shutter: open, block: 0)
    }
}

public struct FieldTarget: Sendable {
    fileprivate struct Shape: Hashable {
        let cells: SIMD3<Int>
        let isVolume: Bool
        var turn = 0
    }

    public let field: Field
    public let texture: any MTLTexture
    public let moments: field_lane?

    public init(_ field: Field, into texture: any MTLTexture, momentsOf lane: field_lane? = nil) { (self.field, self.texture, moments) = (field, texture, lane) }

    fileprivate var cells: SIMD3<Int> { SIMD3(texture.width, texture.height, texture.depth) }
    fileprivate var output: field_output { field_output(texture: texture.gpuResourceID.handle, holds: moments == nil ? .lanes : .moments, lane: moments ?? .x) }

    fileprivate func shape(on device: any MTLDevice, counting turns: inout [Field: [Shape: Int]]) throws(RenderingError) -> Shape {
        try RenderingError.require(texture.device === device, .sameDevice)
        try RenderingError.require([.type2D, .type3D].contains(texture.textureType), .textureType(.type3D))
        try RenderingError.require(texture.sampleCount == 1, .sampleCount(1))
        try RenderingError.require(texture.allows(.shaderWrite), .textureUsage(.shaderWrite))
        let shape = Shape(cells: cells, isVolume: texture.textureType == .type3D)
        var occurrence = shape
        occurrence.turn = turns[field]?[shape] ?? 0
        turns[field, default: [:]][shape] = occurrence.turn + 1
        return occurrence
    }
}

final class FieldDistributions: Sendable {
    private struct Input: Hashable, Sendable {
        let share: FieldShare
        let versions: [FieldPicture: FieldUploads.Version]
    }

    private struct Display: Sendable {
        let requested: SIMD2<Float>
        let answer: (extent: SIMD2<Float>, data: Data)?
    }

    @TaskLocal private static var measuring: Set<FieldShare> = []

    private let distributions: PipelineCache<Input, Data>
    private let earlier: Mutex<BoundedCache<Input, Display>>
    private let refreshes = AsyncLock(keyedBy: Input.self)
    private let measurementSide: UInt16

    init(limits: Renderer.Limits) {
        distributions = PipelineCache(limit: limits.distributions)
        earlier = Mutex(BoundedCache(capacity: limits.distributions))
        measurementSide = limits.measurementSide
    }

    func distribution(for share: FieldShare, pictures: OrderedSet<FieldPicture>, on renderer: Renderer) throws(RenderingError) -> Data {
        let name = share.field.record.name
        try RenderingError.require(!Self.measuring.contains(share), .circular, at: name, stating: "\(name) requests its own unfinished measurement")
        let inputs = try pictures.elements.map { picture throws(RenderingError) in (picture, try renderer.fieldUploads.resolved(picture)) }
        let retained = Dictionary(uniqueKeysWithValues: inputs)
        let versions = retained.mapValues { value in value.version }
        let exact = Input(share: share, versions: versions)
        let display = Input(share: share.anywhere, versions: versions)
        let (old, displaced) = earlier.withLock { held in
            let value = held[display]?.answer
            return (value, held.insert(Display(requested: share.extent, answer: value), forKey: display).displaced)
        }
        extendLifetime(displaced)
        @Sendable func measure() async throws(RenderingError) -> Data {
            let active = Self.measuring.union([share])
            return try await Self.$measuring.withValue(active) {
                await FieldUploads.$retained.withValue(retained) { await Result { () async throws(RenderingError) in try await share.measured(on: renderer, side: self.measurementSide) } }
            }.get()
        }
        switch (old, SubmissionWaits.current) {
        case (let old?, _) where old.extent == share.extent: return old.data
        case (let old?, let waits?) where waits.showsEarlier:
            let refresh = SubmissionWaits.Lookup(exact, from: self, as: Data.self)
            let ready = waits.ready(refresh, requiring: nil) { [self] () async throws(RenderingError) in
                try await refreshes.withLock(for: display) { () async throws(RenderingError) in
                    let requested = earlier.withLock { held in held.peek(display)?.requested }
                    try RenderingError.require(requested == share.extent, .cancelled)
                    let data = try await distributions.value(for: exact, compile: measure)
                    publish(data, for: display, at: share.extent)
                    return data
                }
            }
            return ready ?? old.data
        default:
            let answer = try distributions.prepared(for: exact, requiring: .measuredField(name), compile: measure)
            publish(answer, for: display, at: share.extent)
            return answer
        }
    }

    private func publish(_ answer: Data, for key: Input, at extent: SIMD2<Float>) {
        let displaced = earlier.withLock { entries in entries.peek(key)?.requested == extent ? entries.insert(Display(requested: extent, answer: (extent, answer)), forKey: key).displaced : [] }
        extendLifetime(displaced)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHARES]

extension FieldShare {
    var blank: FieldMeasurement { FieldMeasurement(field, measure, distribution: Data(count: MemoryLayout<field_distribution>.size)) }

    fileprivate var anywhere: Self {
        var share = self
        share.extent = .zero
        return share
    }

    func measurement() throws(RenderingError) -> FieldMeasurement? {
        let pictures = try extent.isFinite && extent.min() > 0 ? field.sources(over: extent) : nil
        switch pictures {
        case let pictures? where pictures.allSatisfy(\.isMeasurable):
            let devices = try pictures.elements.map { picture throws(RenderingError) -> (any MTLDevice)? in
                switch picture.source {
                case .texture(let texture): try picture.sampled(texture).device
                default: nil
                }
            }.compactMap(\.self)
            let renderer = try Renderer.current(for: devices.first)
            try RenderingError.require(devices.allSatisfy { $0 === renderer.device }, .sameDevice)
            let value = try renderer.fieldDistributions.distribution(for: self, pictures: pictures, on: renderer)
            return FieldMeasurement(field, measure, distribution: value)
        default: return nil
        }
    }

    fileprivate func measured(on renderer: Renderer, side: UInt16) async throws(RenderingError) -> Data {
        let length = max(1, min(Int(side), renderer.device.maximumTexture2DExtent))
        let cells = pointwiseMax(SIMD2<Int>((extent / extent.max() * Float(length)).rounded(.up)), .one)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: cells.x, height: cells.y, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        let plane = try renderer.device.texture(descriptor, label: "Fields.Share")
        let found = try renderer.device.buffer(of: field_distribution.self, count: 1, options: .storageModeShared, label: "Fields.Distribution")
        unsafe found.contents().initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<field_distribution>.size)
        let counted = ["shading_area_reached", "shading_area_counted"].map { function in
            Pass(function, bindings: Pass.bindings([plane], buffers: [.buffer(found)]), library: .rendering, grid: .threads(MTLSize(width: cells.x, height: cells.y, depth: 1)))
        }
        _ = try await renderer.run { () throws(RenderingError) in
            try Pass.fields([FieldTarget(field, into: plane)], over: FieldBox(extent), extent: extent).passes
            counted
        }
        defer { extendLifetime(found) }
        return unsafe Data(bytes: found.contents(), count: MemoryLayout<field_distribution>.size)
    }
}

// --- [PLANES]

extension Pass {
    public static func fields(
        _ targets: [FieldTarget], over box: FieldBox, extent: SIMD2<Float>? = nil, time: Double = 0, shutter: Double = 0, content: FieldPicture? = nil,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> (passes: [Self], isMoving: Bool) {
        switch targets.first {
        case nil: return ([], false)
        case let first?:
            let renderer = try Renderer.current(for: first.texture.device)
            let conditions = FieldConditions(extent: extent ?? box.extent, time: time, shutter: shutter, content: content)
            var turns: [Field: [FieldTarget.Shape: Int]] = [:]
            var writes: [StorageIdentity.Region] = []
            var groups: OrderedDictionary<FieldTarget.Shape, [FieldTarget]> = [:]
            try targets.forEach { target throws(RenderingError) in
                let shape = try target.shape(on: renderer.device, counting: &turns)
                let regions = StorageIdentity.regions(of: target.texture)
                try RenderingError.require(!StorageIdentity.overlaps(writes, regions), .disjointStorage)
                writes += regions
                groups[shape, default: []].append(target)
            }
            var opened: [FieldPicture: any MTLTexture] = [:]
            func resolve(_ picture: FieldPicture) throws(RenderingError) -> any MTLTexture {
                try opened[picture].value { () throws(RenderingError) in
                    let texture = try picture.texture(on: renderer.device, made: made)
                    try RenderingError.require(!StorageIdentity.overlaps(writes, StorageIdentity.regions(of: texture)), .disjointStorage)
                    opened[picture] = texture
                    return texture
                }
            }
            let prepared = try Renderer.$active.withValue(renderer) {
                Result { () throws(RenderingError) in
                    try groups.elements.map { shape, members throws(RenderingError) in try writing(members, as: shape, over: box, under: conditions, opening: resolve) }
                }
            }.get()
            return (prepared.map(\.pass), prepared.contains { $0.isMoving })
        }
    }

    private static func writing(
        _ targets: [FieldTarget], as shape: FieldTarget.Shape, over box: FieldBox, under conditions: FieldConditions, opening open: (FieldPicture) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (pass: Self, isMoving: Bool) {
        let stride = RecordArena.aligned(MemoryLayout<UInt32>.stride)
        let length = (targets.count - 1) * stride + MemoryLayout<UInt32>.stride
        let members = targets.enumerated().map { index, target in AuthoredRecord.Member(offset: index * stride, .field(target.field)) }
        let record = AuthoredRecord(name: String(describing: UInt32.self), layout: RecordLayout(of: UInt32.self), stating: Data(count: length), members)
        let lowered = try record.lowered(under: conditions)
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let width = MemoryLayout<MTLResourceID>.stride
        let remaining = targets[0].texture.device.maxBufferLength - lowered.chain.count
        try RenderingError.require(remaining >= 0 && lowered.pictures.count <= remaining / width, .capacity(lowered.pictures.count, limit: max(0, remaining / width)))
        let pictures = try lowered.pictures.map(open)
        var chain: [UInt8] = []
        chain.reserveCapacity(lowered.chain.count + pictures.count * width)
        chain.append(contentsOf: lowered.chain)
        pictures.forEach { picture in withUnsafeBytes(of: picture.gpuResourceID) { bytes in unsafe chain.append(contentsOf: bytes) } }
        let bindings = Self.bindings(buffers: [
            .bytes(chain, accesses: pictures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }),
            .value(box.grid(of: shape.cells, extent: conditions.extent, time: conditions.time, shutter: conditions.shutter)),
            .array(targets.map(\.output), accesses: targets.map { target in PassResourceUsage(resource: target.texture, access: .write(stages: .dispatch)) })
        ])
        let pass = Self(
            shape.isVolume ? "shading_fields_box" : "shading_fields_plane", bindings: bindings, library: .rendering, constants: [Int(field_sparse_constant): .bool(false)],
            grid: .threads(MTLSize(width: shape.cells.x, height: shape.cells.y, depth: shape.cells.z)))
        return (pass, lowered.isMoving)
    }
}
