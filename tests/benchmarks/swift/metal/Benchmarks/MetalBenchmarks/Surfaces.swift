internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import VectorLayout
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

internal let workloadSeed: UInt32 = 0x5F1F_2026

// --- [MODELS] --------------------------------------------------------------------------

internal struct Resolution: Sendable {
    internal let width: Int
    internal let height: Int

    internal static let hdOnly: [Self] = [Self(width: 1_920, height: 1_080)]
    internal static let sweep: [Self] = [Self(width: 512, height: 512), Self(width: 1_920, height: 1_080), Self(width: 3_840, height: 2_160)]

    internal var label: String { "\(width)x\(height)" }
}

internal struct DeterministicLCG: Sendable {
    private var state: UInt64

    internal init(seed: UInt32) { state = UInt64(seed) &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }

    internal mutating func nextUnit() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float((state >> 40) & 0xFF_FFFF) / Float(0x100_0000)
    }

    internal mutating func nextSigned() -> Float { nextUnit() * 2 - 1 }
}

internal struct SharedSurfaces: Sendable {
    internal let device: any MTLDevice
    internal let width: Int
    internal let height: Int
    internal let naturalA: any MTLTexture
    internal let naturalB: any MTLTexture
    internal let output: any MTLTexture
    internal let secondary: any MTLTexture

    internal var allocations: [any MTLAllocation] { [naturalA, naturalB, output, secondary] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func makeTexture(
    device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
    storageMode: MTLStorageMode = .shared, mipmapped: Bool = false
) throws(RenderingError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: mipmapped)
    descriptor.usage = usage
    descriptor.storageMode = storageMode
    return switch device.makeTexture(descriptor: descriptor) {
    case let texture?: texture
    case nil: throw RenderingError(.unavailable(.texture(width: width, height: height)))
    }
}

internal func makeBuffer<Value: BitwiseCopyable>(_ values: [Value], device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
    let made: (any MTLBuffer)? = values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { base in unsafe device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared) }
    }
    return switch made {
    case let buffer?: buffer
    case nil: throw RenderingError(.unavailable(.buffer(bytes: values.count * MemoryLayout<Value>.stride)))
    }
}

internal func upload<Value: BitwiseCopyable>(_ values: [Value], to texture: any MTLTexture, rowBytes: Int) {
    values.withUnsafeBytes { bytes in
        switch bytes.baseAddress {
        case let base?: unsafe texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0, withBytes: base, bytesPerRow: rowBytes)
        case nil: ()
        }
    }
}

internal func naturalTexture(
    device: any MTLDevice, width: Int, height: Int, frame: UInt32, pixelFormat: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: pixelFormat, usage: usage)
    let count = width * height
    var lcg = DeterministicLCG(seed: workloadSeed ^ (frame &* 0x9E37_79B9) ^ UInt32(width &* 31 &+ height))
    switch pixelFormat {
    case .rgba32Float:
        let pixels = (0..<count).map { index -> SIMD4<Float> in
            let row = Float(index / width) / Float(max(1, height))
            let col = Float(index % width) / Float(max(1, width))
            let edge: Float = ((index / width) / 16 + (index % width) / 16).isMultiple(of: 2) ? 0.65 : 0.25
            let red = min(2.0, edge * (0.4 + 0.6 * col) + 0.2 * lcg.nextUnit())
            let green = min(2.0, edge * (0.4 + 0.6 * row) + 0.2 * lcg.nextUnit())
            let blue = min(2.0, 0.3 + 0.5 * (1 - col) + 0.2 * lcg.nextUnit())
            return SIMD4(red, green, blue, 1)
        }
        upload(pixels, to: texture, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride)
    default:
        let pixels = (0..<count).map { index -> SIMD4<Float16> in
            let row = Float(index / width) / Float(max(1, height))
            let col = Float(index % width) / Float(max(1, width))
            let edge: Float = ((index / width) / 16 + (index % width) / 16).isMultiple(of: 2) ? 0.65 : 0.25
            let red = min(1.5, edge * (0.4 + 0.6 * col) + 0.2 * lcg.nextUnit())
            let green = min(1.5, edge * (0.4 + 0.6 * row) + 0.2 * lcg.nextUnit())
            let blue = min(1.5, 0.3 + 0.5 * (1 - col) + 0.2 * lcg.nextUnit())
            return SIMD4(Float16(red), Float16(green), Float16(blue), 1)
        }
        upload(pixels, to: texture, rowBytes: width * MemoryLayout<SIMD4<Float16>>.stride)
    }
    return texture
}

internal func sharedSurfaces(_ resolution: Resolution, pixelFormat: MTLPixelFormat = .rgba16Float) throws(RenderingError) -> SharedSurfaces {
    try sharedSurfaces(width: resolution.width, height: resolution.height, pixelFormat: pixelFormat)
}

internal func sharedSurfaces(width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba16Float) throws(RenderingError) -> SharedSurfaces {
    let device = try Renderer.shared.device
    return try SharedSurfaces(
        device: device, width: width, height: height, naturalA: naturalTexture(device: device, width: width, height: height, frame: 0, pixelFormat: pixelFormat),
        naturalB: naturalTexture(device: device, width: width, height: height, frame: 1, pixelFormat: pixelFormat),
        output: makeTexture(device: device, width: width, height: height, pixelFormat: pixelFormat), secondary: makeTexture(device: device, width: width, height: height, pixelFormat: pixelFormat))
}

internal func depthFloatTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
    let bias: Float = frame == 0 ? 0.15 : 0.28
    let values = (0..<(width * height)).map { index -> Float in
        let col = Float(index % width) / Float(max(1, width))
        let row = Float(index / width) / Float(max(1, height))
        return min(0.95, bias + 0.55 * (0.5 * col + 0.5 * row))
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<Float>.stride)
    return texture
}

internal func nativeDepthTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .depth32Float, usage: [.shaderRead, .renderTarget], storageMode: .private)
    let queue =
        switch device.makeCommandQueue() {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    let command =
        switch queue.makeCommandBuffer() {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    let descriptor = MTLRenderPassDescriptor()
    descriptor.depthAttachment.texture = texture
    descriptor.depthAttachment.loadAction = .clear
    descriptor.depthAttachment.storeAction = .store
    descriptor.depthAttachment.clearDepth = frame == 0 ? 0.42 : 0.64
    let encoder =
        switch command.makeRenderCommandEncoder(descriptor: descriptor) {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    return texture
}

internal func worldPositionTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
    let shift: Float = frame == 0 ? 0 : 0.35
    let values = (0..<(width * height)).map { index -> SIMD4<Float> in
        let across = (Float(index % width) / Float(max(1, width))) * 2 - 1
        let down = (Float(index / width) / Float(max(1, height))) * 2 - 1
        let depth: Float = 3.0 + 1.5 * sin(across * 2.5 + shift) * cos(down * 2.5)
        return SIMD4(across * depth * 0.6, down * depth * 0.4, -depth, 1)
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride)
    return texture
}

internal func worldNormalTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
    let shift: Float = frame == 0 ? 0 : 0.25
    let values = (0..<(width * height)).map { index -> SIMD4<Float> in
        let across = (Float(index % width) / Float(max(1, width))) * 2 - 1
        let down = (Float(index / width) / Float(max(1, height))) * 2 - 1
        let normal = simd_normalize(SIMD3<Float>(0.35 * sin(across * 3 + shift), 0.35 * cos(down * 3), 1))
        return SIMD4(normal, 1)
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride)
    return texture
}

internal func objectIDTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .r32Uint, usage: .shaderRead)
    let offset = frame == 0 ? UInt32(1) : UInt32(2)
    let values = (0..<(width * height)).map { index -> UInt32 in UInt32(((index % width) / 64 + (index / width) / 64) % 8) + offset }
    upload(values, to: texture, rowBytes: width * MemoryLayout<UInt32>.stride)
    return texture
}

internal func motionTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .rg16Float, usage: [.shaderRead, .shaderWrite])
    let direction: Float = frame == 0 ? 1 : -1
    let values = (0..<(width * height)).map { index -> SIMD2<Float16> in
        let across = (Float(index % width) / Float(max(1, width)) - 0.5) * direction
        let down = (Float(index / width) / Float(max(1, height)) - 0.5) * direction
        return SIMD2(Float16(across * 0.02), Float16(down * 0.02))
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<SIMD2<Float16>>.stride)
    return texture
}

internal func scalarR16Texture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .r16Float, usage: [.shaderRead, .shaderWrite])
    let phase: Float = frame == 0 ? 0.2 : 0.7
    let values = (0..<(width * height)).map { index -> Float16 in
        let col = Float(index % width) / Float(max(1, width))
        let row = Float(index / width) / Float(max(1, height))
        return Float16(0.5 + 0.45 * sin((col + phase) * 6.28) * cos((row + phase) * 6.28))
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<Float16>.stride)
    return texture
}

internal func signedDistanceMaskTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    let radius = Float(min(width, height)) * (frame == 0 ? 0.3 : 0.36)
    let centerX = Float(width) * 0.5
    let centerY = Float(height) * 0.5
    let values = (0..<(width * height)).map { index -> SIMD4<Float16> in
        let dx = Float(index % width) - centerX
        let dy = Float(index / width) - centerY
        let distance = hypot(dx, dy) - radius
        let alpha: Float = distance < 0 ? 1 : 0
        return SIMD4(Float16(distance), Float16(max(0, distance)), Float16(max(0, -distance)), Float16(alpha))
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<SIMD4<Float16>>.stride)
    return texture
}

internal func velocity2DTexture(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: width, height: height, pixelFormat: .rg16Float, usage: [.shaderRead, .shaderWrite])
    let spin: Float = frame == 0 ? 1 : -1
    let values = (0..<(width * height)).map { index -> SIMD2<Float16> in
        let x = Float(index % width) / Float(max(1, width)) - 0.5
        let y = Float(index / width) / Float(max(1, height)) - 0.5
        return SIMD2(Float16(-y * spin), Float16(x * spin))
    }
    upload(values, to: texture, rowBytes: width * MemoryLayout<SIMD2<Float16>>.stride)
    return texture
}

internal func rayTextures(device: any MTLDevice, width: Int, height: Int, frame: UInt32) throws(RenderingError) -> (origins: any MTLTexture, directions: any MTLTexture) {
    let origins = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba32Float, usage: .shaderRead)
    let directions = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba32Float, usage: .shaderRead)
    let shift: Float = frame == 0 ? 0 : 0.12
    let originRows = Array(repeating: SIMD4<Float>(shift, 0, 4, 1), count: width * height)
    let directionRows = (0..<(width * height)).map { index -> SIMD4<Float> in
        let u = (Float(index % width) / Float(max(1, width))) * 2 - 1
        let v = (Float(index / width) / Float(max(1, height))) * 2 - 1
        return SIMD4(simd_normalize(SIMD3(u * 0.8, v * 0.5, -1)), 0)
    }
    upload(originRows, to: origins, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride)
    upload(directionRows, to: directions, rowBytes: width * MemoryLayout<SIMD4<Float>>.stride)
    return (origins, directions)
}

internal func defaultViewportCamera(width: Int, height: Int, shift: Float = 0) throws(RenderingError) -> ViewportCamera {
    let aspect = Float(width) / Float(max(1, height))
    let focal: Float = 1.732_050_8
    let near: Float = 0.1
    let far: Float = 100
    let projection = simd_float4x4(columns: (SIMD4(focal / aspect, 0, 0, 0), SIMD4(0, focal, 0, 0), SIMD4(0, 0, far / (near - far), -1), SIMD4(shift, 0, (far * near) / (near - far), 0)))
    return switch ViewportCamera(clipFromWorld: projection) {
    case let camera?: camera
    case nil: throw RenderingError(.unmet(.parameters))
    }
}

internal func defaultViewportPlane() throws(RenderingError) -> ViewportPlane {
    switch ViewportPlane(origin: SIMD3(0, 0, -4), normal: SIMD3(0, 1, 0), xAxis: SIMD3(1, 0, 0)) {
    case let plane?: plane
    case nil: throw RenderingError(.unmet(.parameters))
    }
}

internal func makeViewportAcceleration(renderer: Renderer) async throws(RenderingError) -> ViewportAcceleration {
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
    let instanceBuffer = try makeBuffer(withUnsafeBytes(of: instance) { bytes in unsafe Array(bytes) }, device: device)
    let instanceDescriptor = MTL4InstanceAccelerationStructureDescriptor()
    instanceDescriptor.instanceDescriptorBuffer = MTL4BufferRange(bufferAddress: instanceBuffer.gpuAddress, length: UInt64(instanceBuffer.length))
    instanceDescriptor.instanceCount = 1
    instanceDescriptor.instanceDescriptorStride = MemoryLayout<MTLIndirectAccelerationStructureInstanceDescriptor>.stride
    let tlas = try await renderer.buildAccelerationStructure(instanceDescriptor, reading: [instanceBuffer, blas])
    return ViewportAcceleration(instance: tlas, dependencies: [blas, vertexBuffer, instanceBuffer])
}

internal func makeLineSegments(count: Int, device: any MTLDevice) throws(RenderingError) -> ViewportGeometryBuffer<ViewportLineSegment> {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x1111)
    let segments = (0..<count).map { index in
        let start = SIMD3<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.5, -3 - lcg.nextUnit() * 2)
        let end = start + SIMD3<Float>(lcg.nextSigned() * 0.6, lcg.nextSigned() * 0.6, lcg.nextSigned() * 0.3)
        return ViewportLineSegment(start: start, end: end, arc: 0...1, projectedArc: false, edgeID: UInt32(index))
    }
    return try ViewportGeometryBuffer(segments, device: device)
}

internal func makeMeshVertices(triangles: Int, device: any MTLDevice) throws(RenderingError) -> ViewportGeometryBuffer<ViewportMeshVertex> {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x2222)
    let vertices = (0..<triangles).flatMap { index -> [ViewportMeshVertex] in
        let center = SIMD3<Float>(lcg.nextSigned() * 1.5, lcg.nextSigned() * 1.0, -3.5 - lcg.nextUnit() * 1.5)
        let color = SIMD4<Float>(0.3 + 0.6 * lcg.nextUnit(), 0.3 + 0.6 * lcg.nextUnit(), 0.3 + 0.6 * lcg.nextUnit(), 0.55)
        let id = UInt32(index % 8 + 1)
        return [
            ViewportMeshVertex(position: center + SIMD3(-0.3, -0.25, 0), normal: SIMD3(0, 0, 1), color: color, objectID: id),
            ViewportMeshVertex(position: center + SIMD3(0.3, -0.25, 0.05), normal: SIMD3(0, 0, 1), color: color, objectID: id),
            ViewportMeshVertex(position: center + SIMD3(0, 0.3, -0.05), normal: SIMD3(0, 0, 1), color: color, objectID: id)
        ]
    }
    return try ViewportGeometryBuffer(vertices, device: device)
}

internal func makeGaussians(
    count: Int, degree: ViewportSplats.Harmonics, device: any MTLDevice
) throws(RenderingError) -> (splats: ViewportGeometryBuffer<ViewportGaussian>, harmonics: ViewportGeometryBuffer<SIMD4<Float>>) {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x3333 ^ UInt32(count))
    let axes = simd_float3x3(columns: (SIMD3(0.08, 0, 0), SIMD3(0, 0.08, 0), SIMD3(0, 0, 0.08)))
    let splats = (0..<count).map { _ in ViewportGaussian(center: SIMD3(lcg.nextSigned() * 1.8, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2), opacity: 0.75, covarianceAxes: axes) }
    let coeffCount = Int((degree.rawValue + 1) * (degree.rawValue + 1))
    let coefficients = (0..<(count * coeffCount)).map { index in
        index.isMultiple(of: coeffCount) ? SIMD4<Float>(0.5 + 0.4 * lcg.nextUnit(), 0.4 + 0.4 * lcg.nextUnit(), 0.3 + 0.5 * lcg.nextUnit(), 1) : SIMD4<Float>(0.05, -0.04, 0.03, 0)
    }
    return (try ViewportGeometryBuffer(splats, device: device), try ViewportGeometryBuffer(coefficients, device: device))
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
    case nil: throw RenderingError(.unavailable(.texture(width: size, height: size)))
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

internal func makeRampTexture(device: any MTLDevice, count: Int = 64) throws(RenderingError) -> any MTLTexture {
    let texture = try makeTexture(device: device, width: count, height: 1, pixelFormat: .rgba32Float, usage: .shaderRead)
    let entries = (0..<count).map { index -> SIMD4<Float> in
        let position = Float(index) / Float(max(1, count - 1))
        return SIMD4(0.1 + 0.85 * position, 0.2 + 0.65 * sin(position * .pi), 0.9 - 0.75 * position, 1)
    }
    upload(entries, to: texture, rowBytes: count * MemoryLayout<SIMD4<Float>>.stride)
    return texture
}

internal func caseName(of value: some Any) -> String { String(String(describing: value).prefix { character in character != "(" }) }

internal func variantTags(of value: some Any, adding work: [String: String] = [:]) -> [String: String] { ["variant": caseName(of: value)].merging(work) { _, newest in newest } }

internal func defaultVisualizationRamp() -> VisualizationRamp { VisualizationRamp([SIMD4(0.08, 0.14, 0.36, 1), SIMD4(0.18, 0.62, 0.72, 1), SIMD4(0.95, 0.84, 0.32, 1), SIMD4(0.94, 0.26, 0.18, 1)]) }

internal func vectorPaths(_ count: Int, width: Int, height: Int, phase: Float = 0) -> [VectorPath] {
    (0..<count).map { index in
        let turn = Float(index) * 0.618_034 + phase
        let center = SIMD2<Float>(Float(width) * turn.truncatingRemainder(dividingBy: 1), Float(height) * (turn * 1.7).truncatingRemainder(dividingBy: 1))
        let radius = 24 + Float(index % 9) * 18
        let corners = (0..<4).map { quadrant in center + radius * SIMD2<Float>(cos(Float(quadrant) * .pi / 2), sin(Float(quadrant) * .pi / 2)) }
        let segments: [VectorSegment] = corners.indices.map { quadrant in
            let (start, end) = (corners[quadrant], corners[(quadrant + 1) % corners.count])
            return .cubic(start, start + 0.552_284_8 * (end - center), end + 0.552_284_8 * (start - center), end)
        }
        return VectorPath(
            segments: segments, fillColor: SIMD4(turn.truncatingRemainder(dividingBy: 1), 0.45, 1 - turn.truncatingRemainder(dividingBy: 1), 0.85),
            fillRule: index.isMultiple(of: 3) ? .evenOdd : .nonZero)
    }
}

internal func vectorScene(_ count: Int, resolution: Resolution, phase: Float = 0) -> VectorSceneData {
    VectorGeometry.buildScene(
        paths: vectorPaths(count, width: resolution.width, height: resolution.height, phase: phase), viewportWidth: UInt32(resolution.width), viewportHeight: UInt32(resolution.height))
}
