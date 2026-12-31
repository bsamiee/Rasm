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
        let repeats = period / simd_max(self.extent, SIMD2(repeating: .leastNormalMagnitude))
        let isOwn: Bool = extent == self.extent
        let start: SIMD2<Float> = isOwn ? SIMD2(corner.x, corner.y) : .zero
        let way: SIMD2<Float> = isOwn ? SIMD2(across.x, across.y) : .zero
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
        let versions: [FieldPicture: FieldImages.Version]
    }

    private struct Display: Sendable {
        let requested: SIMD2<Float>
        let answer: Data?
    }

    @TaskLocal private static var measuring: Set<FieldShare> = []
    private let distributions = PipelineCache<Input, Data>(limit: 256)
    private let earlier = Mutex(BoundedCache<Input, Display>(capacity: 256))

    func distribution(for share: FieldShare, pictures: OrderedSet<FieldPicture>, on renderer: Renderer) throws(RenderingError) -> Data {
        let name = share.field.record.name
        try RenderingError.require(!Self.measuring.contains(share), .circular, at: name, stating: "\(name) requests its own unfinished measurement")
        let images = FieldImages.current
        let inputs = try pictures.elements.map { picture throws(RenderingError) in (picture, try images.resolved(picture)) }
        let versions = Dictionary(uniqueKeysWithValues: inputs.map { ($0.0, $0.1.version) })
        let retained = Dictionary(uniqueKeysWithValues: inputs.compactMap { picture, resolved in resolved.image.map { (picture, $0) } })
        let exact = Input(share: share, versions: versions)
        let display = Input(share: share.anywhere, versions: versions)
        let (old, displaced) = earlier.withLock { held in
            let value = held[display]?.answer
            return (value, held.insert(Display(requested: share.extent, answer: value), forKey: display).displaced)
        }
        extendLifetime(displaced)
        let fallback = SubmissionWaits.current?.showsEarlier == true ? old : nil
        let ready = try distributions.ready(for: exact, requiring: fallback == nil ? .measuredField(name) : nil) { [self] () async throws(RenderingError) in
            let active = Self.measuring.union([share])
            let data = try await Self.$measuring.withValue(active) {
                await FieldImages.$retained.withValue(retained) { await Result { () async throws(RenderingError) in try await share.measured(on: renderer) } }
            }.get()
            publish(data, for: display, at: share.extent)
            return data
        }
        ready.map { publish($0, for: display, at: share.extent) }
        return try RenderingError.require(ready ?? fallback, or: .unmet(.measuredField(name)))
    }

    private func publish(_ answer: Data, for key: Input, at extent: SIMD2<Float>) {
        let displaced = earlier.withLock { entries in entries.peek(key)?.requested == extent ? entries.insert(Display(requested: extent, answer: answer), forKey: key).displaced : [] }
        extendLifetime(displaced)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHARES]

extension FieldShare {
    private static let side: Float = 1_024

    fileprivate var anywhere: Self {
        var share = self
        share.extent = .zero
        return share
    }

    var blank: FieldMeasurement { FieldMeasurement(field, measure, distribution: Data(count: MemoryLayout<field_distribution>.size)) }

    func measurement() throws(RenderingError) -> FieldMeasurement? {
        let pictures = try extent.isFinite && extent.min() > 0 ? field.sources(over: extent) : nil
        switch pictures {
        case let pictures? where pictures.allSatisfy(\.isMeasurable):
            let devices = pictures.compactMap { picture -> (any MTLDevice)? in
                switch picture.source {
                case .texture(let texture): texture.device
                default: nil
                }
            }
            let renderer = try Renderer.current(for: devices.first)
            try RenderingError.require(devices.allSatisfy { $0 === renderer.device }, .sameDevice)
            try RenderingError.require(pictures.allSatisfy { $0.part == nil }, .region)
            let value = try renderer.fieldDistributions.distribution(for: self, pictures: pictures, on: renderer)
            return FieldMeasurement(field, measure, distribution: value)
        default: return nil
        }
    }

    fileprivate func measured(on renderer: Renderer) async throws(RenderingError) -> Data {
        let cells = pointwiseMax(SIMD2<Int>((extent / extent.max() * Self.side).rounded(.up)), .one)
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
            try targets.encodeEach { target throws(RenderingError) in
                let shape = try target.shape(on: renderer.device, counting: &turns)
                let regions = StorageIdentity.regions(of: target.texture)
                try RenderingError.require(!StorageIdentity.overlaps(writes, regions), .disjointStorage)
                writes += regions
                groups[shape, default: []].append(target)
            }
            let prepared = try Renderer.$active.withValue(renderer) {
                Result { () throws(RenderingError) in
                    try groups.elements.map { shape, members throws(RenderingError) in try writing(members, as: shape, over: box, under: conditions, avoiding: writes, made: made) }
                }
            }.get()
            return (prepared.map(\.pass), prepared.contains { $0.isMoving })
        }
    }

    private static func writing(
        _ targets: [FieldTarget], as shape: FieldTarget.Shape, over box: FieldBox, under conditions: FieldConditions, avoiding writes: [StorageIdentity.Region],
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (pass: Self, isMoving: Bool) {
        let roots = targets.map { target in AuthoredRecord(UInt32.zero, [.field(target.field, at: \.self)]) }
        let record = roots.dropFirst().reduce(roots[0]) { record, root in record.followed(by: root) }
        let lowered = try record.lowered(under: conditions)
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let device = targets[0].texture.device
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in
            try RenderingError.require(picture.part == nil, .region)
            let texture = try picture.texture(on: device, made: made)
            try RenderingError.require(!StorageIdentity.overlaps(writes, StorageIdentity.regions(of: texture)), .disjointStorage)
            try RenderingError.require(texture.sampleCount == 1, .sampleCount(1))
            try RenderingError.require(texture.allows(.shaderRead), .textureUsage(.shaderRead))
            return texture
        }
        let stride = MemoryLayout<MTLResourceID>.stride
        try RenderingError.require(pictures.count <= (device.maxBufferLength - lowered.chain.count) / stride, .capacity(pictures.count, limit: device.maxBufferLength / stride))
        var chain: [UInt8] = []
        chain.reserveCapacity(lowered.chain.count + pictures.count * stride)
        chain.append(contentsOf: lowered.chain)
        pictures.forEach { picture in withUnsafeBytes(of: picture.gpuResourceID) { bytes in unsafe chain.append(contentsOf: bytes) } }
        let bindings = Self.bindings(buffers: [
            .bytes(chain, accesses: pictures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }),
            .value(box.grid(of: shape.cells, extent: conditions.extent, time: conditions.time, shutter: conditions.shutter)),
            .array(targets.map(\.output), accesses: targets.map { target in PassResourceUsage(resource: target.texture, access: .write(stages: .dispatch)) })
        ])
        let pass = Self(
            shape.isVolume ? "shading_fields_box" : "shading_fields_plane", bindings: bindings, library: .rendering, constants: [40: .bool(false)],
            grid: .threads(MTLSize(width: shape.cells.x, height: shape.cells.y, depth: shape.cells.z)))
        return (pass, lowered.isMoving)
    }
}
