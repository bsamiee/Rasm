internal import Containers
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
internal import ParametersLayout
public import ShadingLayout
internal import Synchronization
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let distributions = PipelineCache<FieldShare, Data>(limit: 256)

private let earlier = Mutex(BoundedCache<FieldShare, Data>(capacity: 256))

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
        let turn: Int
    }

    public let field: Field
    public let texture: any MTLTexture
    public let moments: field_lane?

    public init(_ field: Field, into texture: any MTLTexture, momentsOf lane: field_lane? = nil) { (self.field, self.texture, moments) = (field, texture, lane) }

    fileprivate var cells: SIMD3<Int> { SIMD3(texture.width, texture.height, texture.depth) }

    fileprivate var output: field_output { field_output(texture: texture.gpuResourceID._impl, holds: moments == nil ? .lanes : .moments, lane: moments ?? .x) }

    fileprivate func shape(after earlier: some Sequence<Self>) throws(RenderingError) -> Shape {
        try RenderingError.require([.type2D, .type3D].contains(texture.textureType), .textureType(.type3D))
        return Shape(cells: cells, isVolume: texture.textureType == .type3D, turn: earlier.count { target in target.field == field && target.cells == cells })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHARES]

extension FieldShare {
    private static let side: Float = 1_024

    private var anywhere: Self {
        var share = self
        share.extent = .zero
        return share
    }

    var blank: FieldMeasurement { FieldMeasurement(field, measure, distribution: Data(count: MemoryLayout<field_distribution>.size)) }

    func measurement() throws(RenderingError) -> FieldMeasurement? {
        let isKnowable = extent.isFinite && extent.min() > 0 && field.isMeasurable
        let ready = try isKnowable ? distributions.ready(for: self) { () async throws(RenderingError) in try await measured() } : nil
        let shown = ready ?? (SubmissionWaits.current?.showsEarlier == true ? earlier.withLock { held in held[anywhere] } : nil)
        switch (shown, isKnowable) {
        case (let distribution?, _): return FieldMeasurement(field, measure, distribution: distribution)
        case (nil, true): throw .unmet(.measuredField(field.record.name))
        case (nil, false): return nil
        }
    }

    private func measured() async throws(RenderingError) -> Data {
        let renderer = try Renderer.shared
        let cells = pointwiseMax(SIMD2<Int>((extent / extent.max() * Self.side).rounded(.up)), .one)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: cells.x, height: cells.y, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        let plane = try renderer.device.texture(descriptor, label: "Fields.Share")
        let found = try renderer.device.buffer(copying: blank.distribution.map(\.self).span, label: "Fields.Distribution")
        let counted = ["shading_area_reached", "shading_area_counted"].map { function in
            Pass(function, bindings: Pass.bindings([plane], buffers: [.buffer(found)]), library: .rendering, grid: .threads(MTLSize(width: cells.x, height: cells.y, depth: 1)))
        }
        _ = try await renderer.run { () throws(RenderingError) in
            try Pass.fields([FieldTarget(field, into: plane)], over: FieldBox(extent), extent: extent).passes
            counted
        }
        let distribution = unsafe Data(bytes: found.contents(), count: found.length)
        earlier.withLock { held in held[anywhere] = distribution }
        return distribution
    }
}

// --- [PLANES]

extension Pass {
    public static func fields(
        _ targets: [FieldTarget], over box: FieldBox, extent: SIMD2<Float>? = nil, time: Double = 0, shutter: Double = 0, content: FieldPicture? = nil,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> (passes: [Self], isMoving: Bool) {
        let shaped = try targets.indices.map { index throws(RenderingError) in (shape: try targets[index].shape(after: targets[..<index]), target: targets[index]) }
        let prepared = try OrderedDictionary(grouping: shaped, by: \.shape).elements.map { shape, members throws(RenderingError) in
            try writing(members.map(\.target), as: shape, over: box, under: FieldConditions(extent: extent ?? box.extent, time: time, shutter: shutter, content: content), made: made)
        }
        return (prepared.map(\.pass), prepared.contains { $0.isMoving })
    }

    private static func writing(
        _ targets: [FieldTarget], as shape: FieldTarget.Shape, over box: FieldBox, under conditions: FieldConditions, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (pass: Self, isMoving: Bool) {
        let roots = targets.map { target in AuthoredRecord(UInt32.zero, [.field(target.field, at: \.self)]) }
        let record = roots.dropFirst().reduce(roots[0]) { record, root in record.followed(by: root) }
        let lowered = try record.lowered(under: conditions)
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let device = targets[0].texture.device
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in
            let texture = try picture.texture(on: device, made: made)
            try RenderingError.require(picture.part == nil, .region)
            try RenderingError.require(texture.textureType == picture.form.textureType, .textureType(picture.form.textureType))
            return texture
        }
        let handles = pictures.map(\.gpuResourceID).withUnsafeBytes { bytes in unsafe Array(bytes) }
        let bindings = Self.bindings(buffers: [
            .bytes(Array(lowered.chain) + handles, accesses: pictures.map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }),
            .value(box.grid(of: shape.cells, extent: conditions.extent, time: conditions.time, shutter: conditions.shutter)),
            .array(targets.map(\.output), accesses: targets.map { target in PassResourceUsage(resource: target.texture, access: .write(stages: .dispatch)) })
        ])
        let pass = Self(
            shape.isVolume ? "shading_fields_box" : "shading_fields_plane", bindings: bindings, library: .rendering, constants: [40: .bool(false)],
            grid: .threads(MTLSize(width: shape.cells.x, height: shape.cells.y, depth: shape.cells.z)))
        return (pass, lowered.isMoving)
    }
}

extension field_picture_form {
    fileprivate var textureType: MTLTextureType {
        switch self {
        case .single: .type2D
        case .layers: .type2DArray
        case .volume: .type3D
        }
    }
}
