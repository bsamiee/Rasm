internal import CoreGraphics
internal import CustomDump
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct EffectEncodingTests {

    // --- [PIPELINES]

    @Test(.metal4(within: 900)) func everyStitchableEffectCompiles() async throws {
        let failures = try await EffectLibrary.prewarm(maxConcurrent: MetalDevice.current.maximumConcurrentCompilationTaskCount)
        expectNoDifference(failures, [])
    }

    @Test func aKernelCoversItsOutputAndRefusesOneTextureNamedTwice() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let columns: [UInt8] = [17, 51, 77, 115, 161]
        let rows: [UInt8] = [23, 94, 191]
        let source = try device.makeTexture(width: columns.count, height: rows.count) { x, y in SIMD4(columns[x], rows[y], 101, 255) }
        let target = try device.makeTexture(width: source.width, height: source.height)
        let library = try renderer.pipelineLibrary(bundle: EffectLibrary.bundle)
        let pipeline = try await library.computePipeline(functionName: "field_copy", reflection: PipelineLibrary.bindingReflection)
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let copy = Pass(pipeline: pipeline, bindings: [.texture(0): .textures([target]), key: .texture(source)])
        _ = try await renderer.run([copy])
        let expected = rows.flatMap { row in columns.map { column in SIMD4(column, row, 101, 255) } }
        expectNoDifference(try target.texels(), expected)
        let ambiguous = Pass(pipeline: pipeline, bindings: [.texture(0): .texture(target), key: .texture(source), .texture(input.index): .texture(source)])
        await #expect(throws: RenderingError(.unmet(.argument(key)))) { _ = try await renderer.run([ambiguous]) }
    }

    @Test func aDrawKeepsItsScissorAndIsReadByTheNextPass() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let chart = try device.makeTexture(width: 12, height: 6)
        let output = try device.makeTexture(width: chart.width, height: chart.height)
        let half = SIMD2<Float>(0.5, 1)
        let nodes: [ChartVisualization.TreemapNode] = [
            .init(normalizedRegion: .init(minimum: .zero, extent: half), color: SIMD4(1, 0, 0, 1)), .init(normalizedRegion: .init(minimum: SIMD2(0.5, 0), extent: half), color: SIMD4(0, 1, 0, 1))
        ]
        let rasterization = Pass.Rasterization(scissor: MTLScissorRect(x: 2, y: 1, width: chart.width - 4, height: chart.height - 2))
        let draw = try ChartVisualization.treemap(nodes, into: chart, height: 0, attenuation: 1, light: SIMD3(0, 0, 1), load: .clear, rasterization: rasterization)
        let present = try ImagePresentation().pass(chart, into: output)
        _ = try await renderer.run([draw, present])
        expectNoDifference(try output.texel(3, 3), SIMD4<UInt8>(255, 0, 0, 255))
        expectNoDifference(try output.texel(9, 3), SIMD4<UInt8>(0, 255, 0, 255))
        expectNoDifference(try output.texel(1, 3), SIMD4<UInt8>.zero)
    }

    // --- [TRANSITIONS]

    @Test(arguments: [(CGFloat.zero, SIMD4<Float>(0.1084, 0, 0, 0.502)), (0.5, SIMD4(0.0542, 0, 0.5, 0.751)), (1, SIMD4(0, 0, 1, 1))]) func aReducedTransitionBlendsLinearPremultipliedLight(
        _ progress: CGFloat, _ expected: SIMD4<Float>
    ) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let red = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba8Unorm_srgb) { _, _ in SIMD4<UInt8>(128, 0, 0, 128) }
        let blue = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba8Unorm_srgb) { _, _ in SIMD4<UInt8>(0, 0, 255, 255) }
        let output = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba32Float)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageTransition.mapWipe(.noise()).encode(
                from: red, progress: progress, into: output, graph: &graph, to: blue, pixels: (.init(space: .sRGB, alpha: .straight), nil, .init(space: .extendedLinearSRGB)), budget: .reduced)
        }
        _ = try await ticket.completion()
        let pixel = try output.texel(0, 0, as: SIMD4<Float>.self)
        expectNoDifference(pixel.snapped(to: expected, within: 0.002), expected)
    }

    @Test func aFoldedPanelTakesTheColorOfItsLight() async throws {
        let device = try MetalDevice.current
        let source = try device.makeTexture(width: 8, height: 8) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        let space = PixelEncoding(space: .extendedLinearSRGB)
        func folded(under color: Color) async throws -> SIMD4<Float> {
            let ring = try FrameRing(device: device, depth: .double)
            let output = try device.makeTexture(width: 8, height: 8, pixelFormat: .rgba32Float)
            let material = ImageTransition.Material(light: .init(direction: SIMD3(1, 0, 1), intensity: 3, color: color))
            let ticket = try await ring.submit { graph throws(RenderingError) in
                try ImageTransition.panelFold(folds: 1, depth: 0, shade: 1, material: material).encode(
                    from: source, progress: 0.5, into: output, graph: &graph, pixels: (space, nil, space), budget: .full)
            }
            _ = try await ticket.completion()
            return try output.texel(4, 4, as: SIMD4<Float>.self)
        }
        let red = try await folded(under: Color(.sRGBLinear, red: 1, green: 0, blue: 0))
        let blue = try await folded(under: Color(.sRGBLinear, red: 0, green: 0, blue: 1))
        let mirrored = SIMD4(red.z, red.y, red.x, 1)
        #expect(red.x > red.z)
        expectNoDifference(blue.snapped(to: mirrored, within: 0x1p-10), mirrored)
    }

    // --- [CHAINS]

    @Test(arguments: [(EffectBudget.full, false, SIMD4<UInt8>(128, 128, 128, 255)), (.full, true, SIMD4(0, 0, 0, 255)), (.minimal, false, SIMD4(0, 255, 0, 255))])
    func aChainAppliesOnlyTheEffectsItsBudgetPermits(_ budget: EffectBudget, _ reduceTransparency: Bool, _ expected: SIMD4<UInt8>) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let input = try device.makeTexture(width: 9, height: 9) { _, _ in SIMD4<UInt8>(0, 255, 0, 255) }
        let output = try device.makeTexture(width: input.width, height: input.height)
        let chain = ImageEffectChain {
            ColorGradeEffect.blend(color: .black, opacity: 1)
            GlassEffect.clearGlass(cornerRadii: .zero, tint: .white, tintOpacity: 1, rimOpacity: 0, frost: 0, specularStrength: 0)
            BlurEffect.backdrop(radius: 0, saturation: 1, brightness: 0.5)
        }
        let context = EffectContext(reduceTransparency: reduceTransparency)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try chain.encode(source: input, destination: output, context: context, budget: budget, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ticket.completion()
        let center = try output.texel(output.width / 2, output.height / 2)
        expectNoDifference(center.snapped(to: expected, within: 1), expected)
    }

    // --- [GLASS]

    private static let clearTransmission = GlassEffect.Transmission(transmittance: SIMD3(repeating: 1), recessOpacity: 0)

    @Test(arguments: [
        GlassEffect.clearGlass(
            cornerRadii: SIMD4(repeating: 24), tintOpacity: 0, rimOpacity: 0, bend: 0.18, frost: 0, specularStrength: 0, glass: LensGlass(curve: dielectric_n_bk7.index, index: 0, spread: 4),
            transmission: Self.clearTransmission),
        .liquidLens(
            cornerRadius: 24, thickness: 10, fresnelStrength: 0, tintOpacity: 0, rimOpacity: 0, glass: LensGlass(curve: dielectric_n_bk7.index, index: 1.52, spread: 1.8),
            transmission: Self.clearTransmission)
    ]) func glassBendsItsInsideAndLeavesTheCornersAlone(_ effect: GlassEffect) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let side = 64
        let source = try device.makeTexture(width: side, height: side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let destination = try device.makeTexture(width: side, height: side, pixelFormat: .rgba8Unorm)

        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(source: source, destination: destination, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ring.awaitCompletion(ticket)

        let input = try source.texels()
        let output = try destination.texels()
        let corners = [0, side - 1, side * (side - 1), side * side - 1]
        expectNoDifference(corners.map { output[$0] }, corners.map { input[$0] })
        expectNoDifference(output.filter { Int(max($0.x, $0.y, $0.z)) > Int($0.w) + 1 }, [])
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }
}
