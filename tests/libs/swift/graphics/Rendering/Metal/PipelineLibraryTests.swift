internal import CasePaths
internal import CustomDump
internal import Encoding
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct PipelineLibraryTests {

    // --- [CACHE]

    @Test func concurrentRequestsShareOneCompilation() async throws {
        let library = try PipelineLibrary(device: MetalDevice.current)
        let made = try await withThrowingTaskGroup(of: ObjectIdentifier.self) { group in
            (0..<8).forEach { _ in group.addTask { try await ObjectIdentifier(library.computePipeline(functionName: "vector_tile_bins")) } }
            return try await group.reduce(into: Set()) { made, pipeline in made.insert(pipeline) }
        }
        expectNoDifference(made.count, 1)
    }

    @Test func aPipelineIsReusedOnlyWhereEverySettingAgrees() async throws {
        let library = try PipelineLibrary(device: MetalDevice.current)
        func presenting(
            _ format: MTLPixelFormat = .bgra8Unorm, _ blend: PipelineBlendMode = .premultipliedAlpha, _ writes: MTLColorWriteMask = .all, constants: FunctionConstants? = nil
        ) async throws -> ObjectIdentifier {
            let pipeline = try await library.renderPipeline(
                vertexFunction: "present_vertex", fragmentFunction: "present_fragment", colorPixelFormats: [format], blendModes: [blend], writeMasks: [writes], functionConstants: constants)
            return ObjectIdentifier(pipeline)
        }
        let first = try await presenting()
        let repeated = try await [presenting(), presenting(constants: [:])]
        expectNoDifference(repeated, [first, first])
        let others = try await [first, presenting(.rgba16Float), presenting(.bgra8Unorm, .additive), presenting(.bgra8Unorm, .premultipliedAlpha, .red)]
        expectNoDifference(Set(others).count, 4)
    }

    @Test func aSpecializedPipelineIsReusedForAnEqualDescriptor() async throws {
        let library = try PipelineLibrary(device: MetalDevice.current)
        let base = try await library.renderPipeline(
            vertexFunction: "present_vertex", fragmentFunction: "present_fragment", colorPixelFormats: [.bgra8Unorm], blendModes: [.premultipliedAlpha], unspecialized: true)
        func specialized(_ blend: PipelineBlendMode) async throws -> any MTLRenderPipelineState {
            let descriptor = MTL4RenderPipelineDescriptor()
            let attachment = try #require(descriptor.colorAttachments[0])
            attachment.pixelFormat = .bgra8Unorm
            blend.apply(to: attachment)
            return try await library.specializeRenderPipeline(base, descriptor: descriptor)
        }
        let blended = try await specialized(.premultipliedAlpha)
        let repeated = try await specialized(.premultipliedAlpha)
        let added = try await specialized(.additive)
        #expect(repeated === blended)
        #expect(added !== blended)
    }

    // --- [REFUSALS]

    @Test func missingFunctionsAreNamed() async throws {
        let library = try PipelineLibrary(device: MetalDevice.current)
        await #expect(throws: RenderingError(.functionNotFound(["missing_kernel"]))) { _ = try await library.computePipeline(functionName: "missing_kernel") }
        await #expect(throws: RenderingError(.functionNotFound(["missing_model"]))) { _ = try await library.machineLearningPipeline(functionName: "missing_model") }
    }

    @Test func aBindingTheShaderDeclaresOtherwiseIsRefusedBeforeAnyCommand() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer(device: device)
        let output = try device.makeTexture(width: 4, height: 4)
        let input = try device.makeTexture(width: 4, height: 4)
        let record = [UInt8](repeating: 0, count: MemoryLayout<AdaptiveSharpenParameters>.size)
        func submitted(_ buffers: [Pass.Binding: Pass.Argument], reading input: any MTLTexture) async throws {
            let textures: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(output), .texture(1): .texture(input)]
            _ = try await renderer.submit([Pass("adaptive_sharpen", bindings: textures.merging(buffers) { $1 }, library: .rendering)])
        }
        let unmatched = RenderingError(.unmet(.binding(name: "record", index: 0)))
        await #expect(throws: unmatched) { try await submitted([.buffer(0): .bytes(record.dropLast())], reading: input) }
        await #expect(throws: unmatched) { try await submitted([:], reading: input) }
        await #expect(throws: RenderingError(.unmet(.argument(.buffer(5))))) { try await submitted([.buffer(0): .bytes(record), .buffer(5): .bytes(record)], reading: input) }
        await #expect(throws: RenderingError(.unmet(.disjointStorage))) { try await submitted([.buffer(0): .bytes(record)], reading: output) }
    }

    // --- [ARCHIVES]

    @Test(.temporaryDirectory, .enabled(if: ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] != "1", "Shader validation keeps pipelines out of archives"))
    func anArchiveOpensOnceWrittenAndADamagedOneIsRefused() async throws {
        let device = try MetalDevice.current
        let library = try PipelineLibrary(device: device, capture: .captureBinaries)
        _ = try await library.computePipeline(functionName: "vector_tile_bins")
        let folder = try #require(TemporaryDirectory.current)
        let written = folder.appending(path: "captured.metallib")
        let damaged = folder.appending(path: "damaged.metallib")
        try await library.serializeArchive(to: written)
        try Data("no archive".utf8).write(to: damaged)
        let reader = try PipelineLibrary(device: device)
        try await reader.loadArchive(at: written)
        let refusal = try await #require(throws: RenderingError.self) { try await reader.loadArchive(at: damaged) }
        #expect(refusal.reason.is(\.archiveSerializationFailed))
    }
}
