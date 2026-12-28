internal import Effects
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import Vector
internal import VectorLayout
internal import Viewport
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

internal let workloadSeed: UInt32 = 0x5F1F_2026
internal let blankImage = Image(size: CGSize(width: 1, height: 1)) { _ in }

// --- [TYPES] ---------------------------------------------------------------------------

internal struct Resolution: Sendable {
    internal let width: Int
    internal let height: Int

    internal static let fullHD = Self(width: 1_920, height: 1_080)

    internal var label: String { "\(width)x\(height)" }

    internal func part(from origin: CGFloat, spanning share: CGFloat) -> CGRect {
        let extent = CGSize(width: width, height: height)
        return CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height)
    }

    internal func output<Value>(_ texels: Texels<Value> = Texels<SIMD4<Float16>>.rgba16) throws(RenderingError) -> any MTLTexture {
        let device = try Renderer.shared.device
        do { return try device.output(texels, width, height) } catch { throw .unavailable(.texture(width: width, height: height)) }
    }

    internal func textures(on device: any MTLDevice, _ make: (any MTLDevice, Int, Int, UInt32) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> [any MTLTexture] {
        try (0...1).map { frame throws(RenderingError) in try make(device, width, height, frame) }
    }

    internal func sources(on device: any MTLDevice, of subject: Subject = .photograph) throws(RenderingError) -> [any MTLTexture] {
        try textures(on: device) { device, width, height, frame throws(RenderingError) in try naturalTexture(device: device, width: width, height: height, frame: frame, of: subject) }
    }

    internal func preparedSources(on device: any MTLDevice) async throws(RenderingError) -> [any MTLTexture] {
        let sources = try sources(on: device)
        try await prepareOnGPU(on: device, label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU(sources) }
        return sources
    }

    internal func vectorScene(_ nodes: [VectorNode]) throws(RenderingError) -> VectorScene { VectorScene(try VectorDrawing(nodes), view: VectorView(extent: SIMD2(UInt32(width), UInt32(height)))) }
}

internal enum Subject: Sendable {
    case photograph
    case cutout
    case gradient
    case slope

    fileprivate func shows(_ color: SIMD3<Float>, over ramp: SIMD3<Float>, at point: SIMD2<Float>, in extent: SIMD2<Float>, frame: UInt32) -> SIMD4<Float> {
        switch self {
        case .photograph: SIMD4(color, 1)
        case .cutout: SIMD4(color, 1) * simd_clamp((frame.isMultiple(of: 2) ? 0.42 : 0.36) * extent.y - simd_distance(point, extent / 2) + 0.5, 0, 1)
        case .gradient: SIMD4((ramp * 200).rounded(.down) / 200, 1)
        case .slope: SIMD4(SIMD3(repeating: Self.isAboveSlope(point, height: extent.y) == frame.isMultiple(of: 2) ? 1 : 0), 1)
        }
    }

    private static func slope(at across: Float, height: Float) -> Float { height / 3 + across / 10 }

    private static func isAboveSlope(_ point: SIMD2<Float>, height: Float) -> Bool { point.y + 0.5 < slope(at: point.x + 0.5, height: height) }

    internal static func shareAboveSlope(_ x: Int, _ y: Int, height: Int) -> Float {
        let area = { (depth: Float) in depth < 1 ? 0.5 * max(depth, 0) * max(depth, 0) : depth - 0.5 }
        let (left, right) = (slope(at: Float(x), height: Float(height)) - Float(y), slope(at: Float(x + 1), height: Float(height)) - Float(y))
        return (area(right) - area(left)) / (right - left)
    }
}

internal struct DeterministicLCG: Sendable {
    private var state: UInt64

    internal init(seed: UInt32) {
        state = UInt64(seed)
        _ = nextUnit()
    }

    internal mutating func nextUnit() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(state >> 40) / 0x1p24
    }

    internal mutating func nextSigned() -> Float { nextUnit() * 2 - 1 }
}

internal struct SharedSurfaces: Sendable {
    internal let natural: [any MTLTexture]
    internal let output: any MTLTexture

    internal var device: any MTLDevice { output.device }
    internal var width: Int { output.width }
    internal var height: Int { output.height }

    internal func depth() throws(RenderingError) -> any MTLTexture { try depthFloatTexture(device: device, width: width, height: height, frame: 0) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESOURCES]

internal func makeTexture(
    device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
    storageMode: MTLStorageMode = .shared
) throws(RenderingError) -> any MTLTexture {
    do { return try device.texture(pixelFormat, width, height, usage: usage, storage: storageMode) } catch { throw .unavailable(.texture(width: width, height: height)) }
}

internal func makeTexture3D(device: any MTLDevice, size: Int, pixelFormat: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = .shaderRead) throws(RenderingError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor()
    descriptor.textureType = .type3D
    descriptor.pixelFormat = pixelFormat
    descriptor.width = size
    descriptor.height = size
    descriptor.depth = size
    descriptor.usage = usage
    descriptor.storageMode = .shared
    return switch device.makeTexture(descriptor: descriptor) {
    case let texture?: texture
    case nil: throw RenderingError.unavailable(.texture(width: size, height: size))
    }
}

internal func makeBuffer<Value: BitwiseCopyable>(_ values: [Value], device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
    do { return try device.buffer(values) } catch { throw .unavailable(.buffer(bytes: values.count * MemoryLayout<Value>.stride)) }
}

// --- [TEXTURES]

internal func sampledTexture<Value>(device: any MTLDevice, width: Int, height: Int, texels: Texels<Value>, texel: (Int, Int) -> Value) throws(RenderingError) -> any MTLTexture {
    do { return try device.texture(texels, width, height, usage: .shaderRead, texel) } catch { throw .unavailable(.texture(width: width, height: height)) }
}

internal func naturalTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32, of subject: Subject = .photograph) throws(RenderingError) -> any MTLTexture {
    var lcg = DeterministicLCG(seed: workloadSeed ^ (frame &* 0x9E37_79B9) ^ UInt32(width &* 31 &+ height))
    let edges: [Float] = [0.65, 0.25]
    let extent = SIMD2(Float(width), Float(height))
    let isWarm = !frame.isMultiple(of: 2)
    return try sampledTexture(device: device, width: width, height: height, texels: .rgba16) { x, y in
        let point = SIMD2(Float(x), Float(y))
        let place = point / extent
        let edge = edges[(y / 16 + x / 16) % edges.count]
        let grain = SIMD3(lcg.nextUnit(), lcg.nextUnit(), lcg.nextUnit())
        let ramp = SIMD3(0.4 + 0.6 * place.x, 0.4 + 0.6 * place.y, 0.3 + 0.5 * (1 - place.x))
        let color = ramp * SIMD3(edge, edge, 1) + 0.2 * grain
        let texel = subject.shows(color, over: ramp, at: point, in: extent, frame: frame)
        return SIMD4<Float16>(isWarm ? SIMD4(texel.z, texel.y, texel.x, texel.w) : texel)
    }
}

internal func sharedSurfaces(_ resolution: Resolution, of subject: Subject = .photograph) throws(RenderingError) -> SharedSurfaces {
    let output = try resolution.output()
    return try SharedSurfaces(natural: resolution.sources(on: output.device, of: subject), output: output)
}

internal func depthFloatTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let bias: Float = frame == 0 ? 0.15 : 0.28
    return try sampledTexture(device: device, width: width, height: height, texels: .r32) { x, y -> Float in
        let col = Float(x) / Float(width)
        let row = Float(y) / Float(height)
        return bias + 0.55 * (0.5 * col + 0.5 * row)
    }
}

extension Camera {
    internal func depth(of positions: any MTLTexture) async throws(RenderingError) -> any MTLTexture {
        try await prepareOnGPU(on: positions.device, label: "Depth") { graph throws(RenderingError) in
            let (texture, pass) = try depth(of: positions, in: &graph)
            try graph.encode(pass)
            return texture
        }
    }
}

internal func worldPlace(_ x: Int, _ y: Int, width: Int, height: Int, frame: UInt32) -> SIMD4<Float> {
    let (across, down) = (Float(x) / Float(width) * 2 - 1, Float(y) / Float(height) * 2 - 1)
    let depth: Float = 3.0 + 1.5 * sin(across * 2.5 + (frame == 0 ? 0 : 0.35)) * cos(down * 2.5)
    return SIMD4(across * depth * 0.6, down * depth * 0.4, -depth, 1)
}

internal func worldNormal(_ x: Int, _ y: Int, width: Int, height: Int, frame: UInt32) -> SIMD3<Float> {
    let (across, down) = (Float(x) / Float(width) * 2 - 1, Float(y) / Float(height) * 2 - 1)
    return simd_normalize(SIMD3<Float>(0.35 * sin(across * 3 + (frame == 0 ? 0 : 0.25)), 0.35 * cos(down * 3), 1))
}

internal func worldPositionTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { x, y in worldPlace(x, y, width: width, height: height, frame: frame) }
}

internal func worldNormalTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    try normalTexture(device: device, width: width, height: height, frame: frame) { $0 }
}

internal func normalTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32, _ encode: (SIMD3<Float>) -> SIMD3<Float>) throws(RenderingError) -> any MTLTexture {
    try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { x, y in SIMD4(encode(worldNormal(x, y, width: width, height: height, frame: frame)), 1) }
}

internal func objectIDTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let offset = frame == 0 ? UInt32(1) : UInt32(2)
    return try sampledTexture(device: device, width: width, height: height, texels: .r32UInt) { x, y in UInt32((x / 64 + y / 64) % 8) + offset }
}

internal func motionTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let direction: Float = frame == 0 ? 1 : -1
    return try sampledTexture(device: device, width: width, height: height, texels: .rg16) { x, y -> SIMD2<Float16> in
        let across = (Float(x) / Float(width) - 0.5) * direction
        let down = (Float(y) / Float(height) - 0.5) * direction
        return SIMD2(Float16(across * 0.02), Float16(down * 0.02))
    }
}

internal func scalarR16Texture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let phase: Float = frame == 0 ? 0.2 : 0.7
    return try sampledTexture(device: device, width: width, height: height, texels: .r16) { x, y in
        let col = Float(x) / Float(width)
        let row = Float(y) / Float(height)
        return Float16(0.5 + 0.45 * sin((col + phase) * 6.28) * cos((row + phase) * 6.28))
    }
}

internal func distanceTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32, _ sample: (Float) -> SIMD4<Float16>) throws(RenderingError) -> any MTLTexture {
    let radius = Float(min(width, height)) * (frame == 0 ? 0.3 : 0.36)
    let centerX = Float(width) * 0.5
    let centerY = Float(height) * 0.5
    return try sampledTexture(device: device, width: width, height: height, texels: .rgba16) { x, y -> SIMD4<Float16> in
        let dx = Float(x) - centerX
        let dy = Float(y) - centerY
        return sample(hypot(dx, dy) - radius)
    }
}

internal enum DistancePicture: Sendable {
    case signed
    case normalized(range: Float)

    internal func mask(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
        try distanceTexture(device: device, width: width, height: height, frame: frame) { distance in
            let red =
                switch self {
                case .signed: distance
                case .normalized(let range): min(1, max(0, 0.5 + distance / (2 * max(1, range))))
                }
            return SIMD4(Float16(red), Float16(max(0, distance)), Float16(max(0, -distance)), distance < 0 ? 1 : 0)
        }
    }
}

internal func velocity2DTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let spin: Float = frame == 0 ? 1 : -1
    return try sampledTexture(device: device, width: width, height: height, texels: .rg16) { column, row -> SIMD2<Float16> in
        let x = Float(column) / Float(width) - 0.5
        let y = Float(row) / Float(height) - 0.5
        return SIMD2(Float16(-y * spin), Float16(x * spin))
    }
}

internal func velocity3DTexture(device: any MTLDevice, size: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture3D(device: device, size: size)
    let spin: Float = frame == 0 ? 1 : -1
    let values = (0..<(size * size * size)).map { index -> SIMD4<Float16> in
        let x = Float(index % size) / Float(max(1, size)) - 0.5
        let y = Float((index / size) % size) / Float(max(1, size)) - 0.5
        let z = Float(index / (size * size)) / Float(max(1, size)) - 0.5
        return SIMD4(Float16(-y * spin), Float16(x * spin), Float16(z * 0.2), 1)
    }
    values.withUnsafeBytes { bytes in
        switch bytes.baseAddress {
        case let base?:
            unsafe texture.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0, withBytes: base, bytesPerRow: size * MemoryLayout<SIMD4<Float16>>.stride,
                bytesPerImage: size * size * MemoryLayout<SIMD4<Float16>>.stride)
        case nil: ()
        }
    }
    return texture
}

internal func rayOrigins(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let shift: Float = frame == 0 ? 0 : 0.12
    return try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { _, _ in SIMD4(shift, 0, 4, 1) }
}

internal func rayDirections(device: any MTLDevice, width: Int, height: Int) throws(RenderingError) -> any MTLTexture {
    try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { x, y in
        let u = Float(x) / Float(width) * 2 - 1
        let v = Float(y) / Float(height) * 2 - 1
        return SIMD4(simd_normalize(SIMD3(u * 0.8, v * 0.5, -1)), 0)
    }
}

// --- [VIEWPORT]

internal func defaultViewportCamera(width: Int, height: Int, shift: Float = 0) throws(RenderingError) -> Camera {
    let aspect = Float(width) / Float(max(1, height))
    let focal: Float = 1.732_050_8
    let near: Float = 0.1
    let far: Float = 100
    let projection = simd_float4x4(columns: (SIMD4(focal / aspect, 0, 0, 0), SIMD4(0, focal, 0, 0), SIMD4(0, 0, far / (near - far), -1), SIMD4(shift, 0, (far * near) / (near - far), 0)))
    return switch Camera(clipFromScene: projection) {
    case let camera?: camera
    case nil: throw RenderingError.unmet(.parameters)
    }
}

internal func levelPlane() throws(RenderingError) -> ModelPlane {
    switch ModelPlane(origin: .zero, normal: SIMD3(0, 0, 1), across: SIMD3(1, 0, 0)) {
    case let plane?: plane
    case nil: throw RenderingError.unmet(.parameters)
    }
}

internal func makeSurfaceRays(renderer: Renderer) async throws(RenderingError) -> SurfaceRays {
    let device = renderer.device
    let vertices: [SIMD3<Float>] = [SIMD3(-2, -1, -4), SIMD3(2, -1, -4), SIMD3(0, 2, -4), SIMD3(-1.5, -0.5, -2.5), SIMD3(1.5, -0.5, -2.5), SIMD3(0, 1.5, -2.5)]
    let vertexBuffer = try makeBuffer(vertices, device: device)
    let triangle = MTL4AccelerationStructureTriangleGeometryDescriptor()
    triangle.vertexBuffer = MTL4BufferRange(bufferAddress: vertexBuffer.gpuAddress, length: UInt64(vertexBuffer.length))
    triangle.vertexFormat = .float3
    triangle.vertexStride = MemoryLayout<SIMD3<Float>>.stride
    triangle.triangleCount = vertices.count / 3
    let primitiveDescriptor = MTL4PrimitiveAccelerationStructureDescriptor()
    primitiveDescriptor.geometryDescriptors = [triangle]
    let blas = try await renderer.buildAccelerationStructure(primitiveDescriptor, reading: [vertexBuffer])

    let instance = MTLIndirectAccelerationStructureInstanceDescriptor(
        transformationMatrix: MTLPackedFloat4x3(columns: (MTLPackedFloat3Make(1, 0, 0), MTLPackedFloat3Make(0, 1, 0), MTLPackedFloat3Make(0, 0, 1), MTLPackedFloat3Make(0, 0, 0))), options: .opaque,
        mask: 0xFF, intersectionFunctionTableOffset: 0, userID: 0, accelerationStructureID: blas.gpuResourceID)
    let instanceBuffer = try makeBuffer([instance], device: device)
    let instanceDescriptor = MTL4InstanceAccelerationStructureDescriptor()
    instanceDescriptor.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instanceBuffer.gpuAddress, length: UInt64(instanceBuffer.length))
    instanceDescriptor.instanceCount = 1
    instanceDescriptor.instanceDescriptorStride = MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride
    let tlas = try await renderer.buildAccelerationStructure(instanceDescriptor, reading: [instanceBuffer, blas])
    return SurfaceRays(tlas, dependencies: [blas, vertexBuffer, instanceBuffer])
}

internal func makeLineScene(count: Int, device: any MTLDevice) async throws(RenderingError) -> ModelScene {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x1111)
    let ends = (0..<count).flatMap { _ in
        let start = SIMD3<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.5, -3 - lcg.nextUnit() * 2)
        return [start, start + SIMD3<Float>(lcg.nextSigned() * 0.6, lcg.nextSigned() * 0.6, lcg.nextSigned() * 0.3)]
    }
    let lines = (0..<UInt32(count)).map { line in SIMD2(2 * line, 2 * line + 1) }
    return ModelScene([ModelObject(id: 1, mesh: try await SurfaceMesh(positions: .single(ends), triangles: [], lines: lines, on: device))])
}

internal func makeGaussians(
    count: Int, degree: ViewportGaussian.Harmonics.Degree, device: any MTLDevice
) throws(RenderingError) -> (splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<ViewportGaussian.Harmonic>) {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x3333 ^ UInt32(count))
    let axes = simd_float3x3(diagonal: SIMD3(repeating: 0.08))
    let splats = (0..<count).map { _ in ViewportGaussian(center: SIMD3(lcg.nextSigned() * 1.8, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2), opacity: 0.75, covarianceAxes: axes) }
    let coefficients = (0..<(count * degree.coefficients)).map { index in
        ViewportGaussian.Harmonic(index.isMultiple(of: degree.coefficients) ? SIMD3(0.5 + 0.4 * lcg.nextUnit(), 0.4 + 0.4 * lcg.nextUnit(), 0.3 + 0.5 * lcg.nextUnit()) : SIMD3(0.05, -0.04, 0.03))
    }
    return (try ViewportGeometryBuffer(splats, device: device), try ViewportGeometryBuffer(coefficients, device: device))
}

// --- [COLOR_RAMPS]

internal func makeRampTexture(device: any MTLDevice, count: Int = 64) throws(RenderingError) -> any MTLTexture {
    try sampledTexture(device: device, width: count, height: 1, texels: .rgba32) { index, _ -> SIMD4<Float> in
        let position = Float(index) / Float(max(1, count - 1))
        return SIMD4(0.1 + 0.85 * position, 0.2 + 0.65 * sin(position * .pi), 0.9 - 0.75 * position, 1)
    }
}

internal func defaultVisualizationRamp() throws(RenderingError) -> VisualizationRamp {
    try VisualizationRamp([SIMD4(0.08, 0.14, 0.36, 1), SIMD4(0.18, 0.62, 0.72, 1), SIMD4(0.95, 0.84, 0.32, 1), SIMD4(0.94, 0.26, 0.18, 1)])
}

// --- [VECTOR_NODES]

internal let vectorPathArea: Float = (0..<9).map { index in Float.pi * pow(24 + Float(index) * 18, 2) }.reduce(0) { total, area in total + area } / 9

internal func vectorNodes(_ count: Int, resolution: Resolution, phase: Float = 0) -> [VectorNode] {
    (0..<count).map { index in
        let turn = Float(index) * 0.618_034 + phase
        let center = SIMD2<Float>(Float(resolution.width) * turn.truncatingRemainder(dividingBy: 1), Float(resolution.height) * (turn * 1.7).truncatingRemainder(dividingBy: 1))
        let radius = 24 + Float(index % 9) * 18
        let corners = (0..<4).map { (quadrant: Int) -> SIMD2<Float> in
            let angle = Float(quadrant) * Float.pi / 2
            let direction = SIMD2<Float>(cos(angle), sin(angle))
            return center + radius * direction
        }
        let segments: [VectorSegment] = corners.indices.map { quadrant in
            let (start, end) = (corners[quadrant], corners[(quadrant + 1) % corners.count])
            return .cubic(start, start + 0.552_284_8 * (end - center), end + 0.552_284_8 * (start - center), end)
        }
        let share = turn.truncatingRemainder(dividingBy: 1)
        return .fill(VectorPath(segments), with: VectorPaint(SIMD4(share, 0.45, 1 - share, 0.85)), rule: index.isMultiple(of: 3) ? .evenodd : .nonzero)
    }
}
