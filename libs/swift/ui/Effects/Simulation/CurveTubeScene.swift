@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct CubicTube: Equatable, Sendable {
    public var start: SIMD4<Float>
    public var startHandle: SIMD4<Float>
    public var endHandle: SIMD4<Float>
    public var end: SIMD4<Float>
    public var color: SIMD4<Float>

    public init(start: SIMD4<Float>, startHandle: SIMD4<Float>, endHandle: SIMD4<Float>, end: SIMD4<Float>, color: SIMD4<Float>) {
        self.start = start
        self.startHandle = startHandle
        self.endHandle = endHandle
        self.end = end
        self.color = color
    }

    fileprivate var controls: [SIMD4<Float>] { [start, startHandle, endHandle, end] }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct CurveTubeScene: Sendable {
    private let acceleration: any MTLAccelerationStructure
    private let points: any MTLBuffer
    private let colors: any MTLBuffer

    // --- [BUILD]

    public static func build(_ curves: [CubicTube], using renderer: Renderer) async throws(RenderingError) -> Self {
        let device = renderer.device
        let limit = min(Int(UInt32.max) / 4, device.maxBufferLength / (4 * MemoryLayout<SIMD4<Float>>.stride))
        try RenderingError.require(device.supportsRaytracing, .rayTracing)
        try RenderingError.require(device.supportsFamily(.apple9), .deviceFamily(.apple9))
        try RenderingError.require(curves.count <= limit, .capacity(curves.count, limit: limit))
        try RenderingError.require(
            !curves.isEmpty && curves.allSatisfy { curve in curve.controls.allSatisfy { p in p.x.isFinite && p.y.isFinite && p.z.isFinite && p.w.isFinite && p.w > 0 } }, .parameters)
        let controls = curves.flatMap(\.controls)
        let points = try upload(controls.flatMap { point in [point.x, point.y, point.z] }, device: device, label: "Curve.Controls")
        let radii = try upload(controls.map(\.w), device: device, label: "Curve.Radii")
        let colors = try upload(curves.map(\.color), device: device, label: "Curve.Materials")
        let indices = try upload(curves.indices.map { UInt32(4 * $0) }, device: device, label: "Curve.Indices")
        let geometry = MTL4AccelerationStructureCurveGeometryDescriptor()
        geometry.controlPointBuffer = MTL4BufferRange(bufferAddress: points.gpuAddress, length: UInt64(points.length))
        geometry.controlPointCount = controls.count
        geometry.radiusBuffer = MTL4BufferRange(bufferAddress: radii.gpuAddress, length: UInt64(radii.length))
        geometry.indexBuffer = MTL4BufferRange(bufferAddress: indices.gpuAddress, length: UInt64(indices.length))
        geometry.indexType = .uint32
        geometry.segmentCount = curves.count
        geometry.segmentControlPointCount = 4
        geometry.curveBasis = .bezier
        geometry.curveEndCaps = .sphere
        geometry.opaque = true
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [geometry]
        let acceleration = try await renderer.buildAccelerationStructure(descriptor, reading: [points, radii, indices])
        acceleration.label = "Curve.AccelerationStructure"
        return Self(acceleration: acceleration, points: points, colors: colors)
    }

    private static func upload<Value: BitwiseCopyable>(_ values: [Value], device: any MTLDevice, label: String) throws(RenderingError) -> any MTLBuffer {
        let buffer = values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { address in unsafe device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared) } }
        switch buffer {
        case let buffer?:
            buffer.label = label
            return buffer
        case nil: throw .init(.unavailable(.buffer(bytes: values.count * MemoryLayout<Value>.stride)))
        }
    }

    // --- [TRACE]

    public func encode(
        origins: any MTLTexture, directions: any MTLTexture, destination: any MTLTexture, distances: ClosedRange<Float>, light: SIMD3<Float>, into graph: inout PassGraph, ambient: Float = 0.28
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [origins, directions], device: device)
        let validDistances = distances.lowerBound.isFinite && distances.upperBound.isFinite && distances.lowerBound >= 0 && distances.upperBound > distances.lowerBound
        let lightLengthSquared = simd_length_squared(light)
        let valid = acceleration.device === device && validDistances && ambient.isFinite && lightLengthSquared.isFinite && lightLengthSquared > 0
        try RenderingError.require(valid, .parameters)
        let direct = simd_normalize(light)
        let pass = Pass(
            "curve_tubes",
            bindings: [
                .texture(0): .texture(destination), .texture(1): .texture(origins), .texture(2): .texture(directions), .accelerationStructure(0): .accelerationStructure(acceleration),
                .buffer(1): .buffer(points), .buffer(2): .buffer(colors), .buffer(3): .value(SIMD4(direct.x, direct.y, direct.z, min(max(ambient, 0), 1))),
                .buffer(4): .value(SIMD2(distances.lowerBound, distances.upperBound))
            ], library: .bundle(EffectLibrary.bundle))
        try EffectLibrary.encode([pass], into: &graph)
    }
}
