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

    public static func build(_ curves: [CubicTube], using renderer: Renderer) async throws(MetalPipelineError) -> Self {
        let device = renderer.device
        let valid =
            device.supportsRaytracing && device.supportsFamily(.apple9) && !curves.isEmpty && curves.count <= min(Int(UInt32.max) / 4, device.maxBufferLength / (4 * MemoryLayout<SIMD4<Float>>.stride))
            && curves.allSatisfy { curve in curve.controls.allSatisfy { p in p.x.isFinite && p.y.isFinite && p.z.isFinite && p.w.isFinite && p.w > 0 } }
        try PassGraph.require(valid, subject: "Curve tubes", message: "Address-driven curve builds require Apple9 ray tracing and finite cubic controls with positive radii")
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

    private static func upload<Value: BitwiseCopyable>(_ values: [Value], device: any MTLDevice, label: String) throws(MetalPipelineError) -> any MTLBuffer {
        let buffer = values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { address in unsafe device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared) } }
        switch buffer {
        case let buffer?:
            buffer.label = label
            return buffer
        case nil: throw .init(subject: label, reason: .resourceCreationFailed(label))
        }
    }

    // --- [TRACE]

    public func encode(
        origins: any MTLTexture, directions: any MTLTexture, destination: any MTLTexture, distances: ClosedRange<Float>, light: SIMD3<Float>, into graph: inout PassGraph, ambient: Float = 0.28
    ) throws(MetalPipelineError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [origins, directions], device: device)
        let validDistances = distances.lowerBound.isFinite && distances.upperBound.isFinite && distances.lowerBound >= 0 && distances.upperBound > distances.lowerBound
        let lightLengthSquared = simd_length_squared(light)
        let valid = acceleration.device === device && validDistances && ambient.isFinite && lightLengthSquared.isFinite && lightLengthSquared > 0
        try PassGraph.require(valid, subject: "Curve tubes", message: "Incompatible curve ray distances or lighting")
        let direct = simd_normalize(light)
        let lighting = try graph.scratch.allocate(SIMD4(direct.x, direct.y, direct.z, min(max(ambient, 0), 1))).gpuAddress
        let depth = try graph.scratch.allocate(SIMD2(distances.lowerBound, distances.upperBound)).gpuAddress
        let dispatch = ProceduralDispatch(
            "curve_tubes", output: destination, inputs: [origins, directions], buffers: [.resource(acceleration.gpuResourceID), .buffer(points), .buffer(colors), .address(lighting), .address(depth)],
            reads: [acceleration, points, colors])
        try ProceduralDispatch.encode([dispatch], into: &graph)
    }
}
