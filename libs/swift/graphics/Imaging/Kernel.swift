internal import Foundation
internal import IOSurface
@unsafe @preconcurrency package import Metal
public import Rendering
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ImageKernel: ShaderRecord {}

extension ImageKernel { public static var library: Pass.Library { .imaging } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ShaderBundle { public static let imaging = Self(.module, digest: shaderInterfaceDigest) }

extension Pass.Library { public static var imaging: Self { .bundle(.imaging) } }

extension Pass.Plan {
    @safe init<Record: BitwiseCopyable & Sendable, Role: RawRepresentable<UInt32> & Hashable>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int, _ record: Record,
        size: SIMD2<Int>? = nil, sampling: [Role: (any MTLTexture)?], writing: [Role: (any MTLTexture)?], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil
    ) { unsafe self.init(planner, size: size, sampling: sampling, writing: writing, making: making, stream: stream, step: step) { _ in record } }

    @unsafe init<Record, Role: RawRepresentable<UInt32> & Hashable>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
        size: SIMD2<Int>? = nil, sampling: [Role: (any MTLTexture)?] = [:], writing: [Role: (any MTLTexture)?], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil,
        reaching: [any MTLResource] = [], record: @escaping @Sendable (RecordArena) -> Record
    ) {
        unsafe self.init(
            planner, size: size, reading: sampling.resources, writing: writing.resources, making: making, stream: stream, step: step, library: .imaging, reaching: reaching, record: record)
    }
}

extension Dictionary where Value == (any MTLTexture)? { var resources: [Key: Pass.Plan.Resource] { compactMapValues { texture in texture.map { .texture($0) } } } }

extension Dictionary where Value == any MTLTexture { var resources: [Key: Pass.Plan.Resource] { mapValues { texture in .texture(texture) } } }

@unsafe func listed<Row>(_ first: UnsafePointer<Row>?, _ count: UInt32) -> [Row] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : Int(count))) }

extension RawRepresentable<UInt32> where Self: Hashable {
    func binding<Value>(_ values: some Sequence<Value>) -> [Self: Value] {
        Dictionary(uniqueKeysWithValues: zip(rawValue...UInt32.max, values).compactMap { number, value in Self(rawValue: number).map { role in (role, value) } })
    }

    func numbering<Value>(_ values: [Value], limit: Int = .max) throws(RenderingError) -> [Self: Value] {
        try RenderingError.require(values.count <= limit, .capacity(values.count, limit: limit))
        let bound = binding(values)
        try RenderingError.require(bound.count == values.count, .capacity(values.count, limit: bound.count))
        return bound
    }

    package func resources(following pictures: [any MTLTexture], beside own: [Self: (any MTLTexture)?] = [:], limit: Int = .max) throws(RenderingError) -> [Self: Pass.Plan.Resource] {
        try own.compactMapValues(\.self).merging(numbering(pictures, limit: limit)) { own, _ in own }.mapValues { texture in .texture(texture) }
    }
}

extension RecordArena { @unsafe func chain(_ fields: Data) -> UnsafeRawPointer? { unsafe fields.isEmpty ? nil : UnsafeRawPointer(copy(fields)) } }

extension MTLDevice {
    func texture(
        width: Int, height: Int, format: MTLPixelFormat = .rgba32Float, storage: MTLStorageMode = .private, usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
        over plane: (surface: IOSurfaceRef, index: Int)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (storage, usage)
        return try texture(descriptor, over: plane)
    }
}
