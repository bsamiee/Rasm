internal import Dispatch
internal import Foundation
internal import ImagingLayout
package import Metal
package import Testing

// --- [TYPES] ---------------------------------------------------------------------------

package final class MetalDevice: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal private static var selected: (any MTLDevice)?

    private let capability: Comment?
    private let patience: Int
    private let supports: @Sendable (any MTLDevice) -> Bool

    fileprivate init(_ capability: Comment?, within patience: Int, supporting supports: @escaping @Sendable (any MTLDevice) -> Bool) {
        self.capability = capability
        self.patience = patience
        self.supports = supports
    }

    package var isRecursive: Bool { true }

    package static var current: any MTLDevice { get throws { try #require(selected, "Requires a scoped Metal device", sourceLocation: Test.current?.sourceLocation ?? #Testing::sourceLocation) } }

    package func scopeProvider(for test: Test, testCase: Test.Case?) -> MetalDevice? { testCase != nil && test.traits.lazy.compactMap({ $0 as? MetalDevice }).first === self ? self : nil }

    package func provideScope(for test: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let requirements = test.traits.compactMap { $0 as? MetalDevice }
        let compatible = MTLCreateSystemDefaultDevice().flatMap { device in device.supportsFamily(.metal4) && requirements.allSatisfy { $0.supports(device) } ? device : nil }
        let features = requirements.compactMap { $0.capability?.rawValue }
        let reason: Comment = features.isEmpty ? "Requires a Metal 4 device" : "Requires a Metal 4 device supporting \(features.joined(separator: ", "))"
        let device = try #require(compatible, reason, sourceLocation: test.sourceLocation)
        let patience = requirements.map(\.patience).max() ?? patience
        let overdue = DispatchWorkItem { [name = test.name] in
            FileHandle.standardError.write(Data("\(name) ran past \(patience) seconds, and the run ends before it sends the GPU more work\n".utf8))
            _exit(EXIT_FAILURE)
        }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .seconds(patience), execute: overdue)
        defer { overdue.cancel() }
        try await Self.$selected.withValue(device) { try await body() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == MetalDevice {
    package static var metal4: Self { .metal4(nil) }

    package static func metal4(_ capability: Comment? = nil, within patience: Int = 120, supporting supports: @escaping @Sendable (any MTLDevice) -> Bool = { _ in true }) -> Self {
        Self(capability, within: patience, supporting: supports)
    }
}

// --- [TEXTURES]

private func rowBytes<Pixel>(of _: Pixel.Type, in format: MTLPixelFormat, width: Int) throws -> Int {
    let block = PixelLayout(format: format, options: []).block
    let stride = MemoryLayout<Pixel>.stride
    try #require(block.width == 1 && block.height == 1 && block.bytes == stride, "\(Pixel.self) is no texel of pixel format \(format.rawValue)")
    return width * stride
}

extension MTLDevice {
    package func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .shared
    ) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        return try #require(makeTexture(descriptor: descriptor))
    }

    package func makeTexture<Pixel: FullyInhabited>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = .shaderRead, texel: (_ x: Int, _ y: Int) -> Pixel
    ) throws -> any MTLTexture {
        let bytesPerRow = try rowBytes(of: Pixel.self, in: pixelFormat, width: width)
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage)
        (0..<(width * height)).map { texel($0 % width, $0 / width) }.withUnsafeBytes { data in
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow)
        }
        return texture
    }
}

extension MTLTexture {
    package func texels<Pixel: ConvertibleFromBytes>(as type: Pixel.Type = SIMD4<UInt8>.self) throws -> [Pixel] {
        let bytesPerRow = try rowBytes(of: type, in: pixelFormat, width: width)
        return unsafe Array(unsafeUninitializedCapacity: width * height) { pixels, initialized in
            unsafe getBytes(pixels.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            initialized = pixels.count
        }
    }

    package func texel<Pixel: ConvertibleFromBytes>(_ x: Int, _ y: Int, as type: Pixel.Type = SIMD4<UInt8>.self) throws -> Pixel { try texels(as: type)[y * width + x] }
}

// --- [COMPARISONS]

extension SIMD4 where Scalar == UInt8 {
    package func snapped(to reference: Self, within tolerance: UInt8) -> Self { (pointwiseMax(self, reference) &- pointwiseMin(self, reference)).max() > tolerance ? self : reference }
}

extension SIMD where Scalar: FloatingPoint {
    package func snapped(to reference: Self, within tolerance: Scalar) -> Self { all(((self - reference) .<= tolerance) .& ((reference - self) .<= tolerance)) ? reference : self }
}

extension Array where Element: SIMD, Element.Scalar: FloatingPoint {
    package func snapped(to reference: Self, within tolerance: Element.Scalar) -> Self { zip(self, reference).map { value, target in value.snapped(to: target, within: tolerance) } }
}

extension Collection where Element == any MTLBinding {
    package func expectBuffer<Record>(_: Record.Type, at index: Int, fields: [PartialKeyPath<Record>] = [], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let reflected = first { $0.type == .buffer && $0.index == index } as? any MTLBufferBinding
        let buffer = try #require(reflected, "No buffer \(index) for \(Record.self)", sourceLocation: sourceLocation)
        let pointer = buffer.bufferPointerType
        let layout = [pointer?.dataSize ?? buffer.bufferDataSize, pointer?.alignment ?? buffer.bufferAlignment]
        #expect(layout == [MemoryLayout<Record>.stride, MemoryLayout<Record>.alignment], "\(buffer.name) at buffer \(index) is no \(Record.self)", sourceLocation: sourceLocation)
        #expect(buffer.isUsed, "\(buffer.name) at buffer \(index) goes unread", sourceLocation: sourceLocation)
        let offsets = fields.map { MemoryLayout<Record>.offset(of: $0) }
        let members = (buffer.bufferStructType ?? pointer?.elementStructType())?.members.map { Optional($0.offset) } ?? []
        #expect(fields.isEmpty || members == offsets, "\(buffer.name) at buffer \(index) places its members unlike \(Record.self)", sourceLocation: sourceLocation)
    }
}
