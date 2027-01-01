internal import CoreGraphics
internal import Effects
internal import Fixtures
internal import Foundation
internal import Halos
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct HaloMetalTests {
    private let black = SIMD4<Float16>(0, 0, 0, 1)
    private let tint = SIMD4<Float16>(0.125, 0.5, 0.75, 1)

    private let halo: Halo
    private let renderer: Renderer

    init() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let components = tint.indices.map { [tint] in CGFloat(tint[$0]) }
        let color = try #require(CGColor(colorSpace: space, components: components))
        halo = try Halo(radius: 7.5, color: .stated(Color(cgColor: color)))
        renderer = try Renderer(device: GPU.current.device)
    }

    @MainActor private func draw(_ effect: some DrawnEffect, named entry: String, atFive expected: SIMD4<Float16>) async throws {
        let ring = renderer.offscreen
        let source = try renderer.device.texture(.rgba16, 21, 21) { _, _ in black }
        let frame = EffectFrame(covering: source)
        let output = try renderer.device.output(.rgba16, source.width, source.height)
        let textures = EffectTextures(source: source, destination: output, session: ComputeEffectSession(ring: ring))
        _ = try await ring.submit { graph throws(RenderingError) in try graph.encode(effect, textures, in: frame) }.completion()
        let texture = try output.raster(.rgba16)
        let pass: Shader? =
            switch effect.inlinePass(in: frame) {
            case .color(let shader): shader
            case .unsupported(let reason): throw reason
            default: nil
            }
        let shader = try #require(pass, "Expected the color pass for \(entry)")
        #expect(shader.function.name == entry)
        try await shader.compile(as: .colorEffect)
        let view = ImageRenderer(content: Color.black.frame(width: frame.bounds.width, height: frame.bounds.height).colorEffect(shader))
        view.scale = 1
        view.colorMode = .extendedLinear
        let image = try #require(view.cgImage)
        try #require(image.width == source.width)
        try #require(image.height == source.height)
        let layout = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
        let rendered = try CGImage.drawn(width: image.width, height: image.height, space: CGColorSpace.extendedLinearDisplayP3, layout: layout, bitsPerComponent: 16) { context in
            context.contentToneMappingInfo = .none
            context.draw(image, in: frame.bounds)
        }
        let data = try #require(rendered.dataProvider?.data as Data?)
        let y = rendered.height / 2
        try #require(data.count >= (y + 1) * rendered.bytesPerRow)
        [(0, black), (5, expected), (10, tint), (14, tint)].forEach { x, target in
            let offset = y * rendered.bytesPerRow + x * MemoryLayout<SIMD4<Float16>>.stride
            let pixel = data.bytes.load(fromByteOffset: offset, as: SIMD4<Float16>.self)
            #expect(texture[x, y].snapped(to: target, within: .ulpOfOne) == target, "\(entry) texture x = \(x)")
            #expect(pixel.snapped(to: target, within: .ulpOfOne) == target, "\(entry) view x = \(x)")
        }
    }

    @Test func theLibraryPublishesTheShaderAndItsRecordLayout() async throws {
        let library = try renderer.pipelineLibrary(bundle: Halo.shaders)
        let digest = try #require(Halo.shaders.digest)
        let entries = ["Ring", "Ring_varied", "Ring_view", "Ring_view_varied", String(format: "layout_%016llx", digest)]
        #expect(Set(entries).isSubset(of: library.library.functionNames))

        func input(_ name: String) async throws -> any MTLBufferBinding {
            let pipeline = try await library.pipeline(for: ComputeRequest(name))
            return try #require(pipeline.reflection?.bindings.first { $0.type == .buffer && $0.index == 1 } as? any MTLBufferBinding)
        }
        let draw = try await input("Ring")
        #expect(draw.isUsed)
        let binding = try await input("ring_layout")
        let record = try #require(binding.bufferStructType)
        #expect(binding.isUsed)
        #expect(binding.bufferDataSize == 32)
        let members = record.members
        #expect(members.map(\.offset) == [0, 16])
        #expect(members.map(\.dataType) == [.float, .float4])
        #expect(MemoryLayout<Ring>.stride == binding.bufferDataSize)
        #expect(MemoryLayout<Ring>.offset(of: \.radius) == members.first?.offset)
        #expect(MemoryLayout<Ring>.offset(of: \.color) == members.last?.offset)

        let ring = Ring(radius: 7.5, color: SIMD4(tint))
        let bytes = try RecordRows([ring], storage: halo.storage).bytes
        try #require(bytes.count == MemoryLayout<SIMD8<Float>>.stride)
        let values = bytes.bytes.load(fromByteOffset: 0, as: SIMD8<Float>.self)
        #expect(values == SIMD8(7.5, 0, 0, 0, 0.125, 0.5, 0.75, 1))
    }

    @MainActor @Test func aFixedRadiusCoversBothSidesOfTheCenter() async throws { try await draw(halo, named: "Ring_view", atFive: tint) }
    @MainActor @Test func theRampShortensTheRadiusOnTheLeft() async throws { try await draw(halo.varied, named: "Ring_view_varied", atFive: black) }
}
