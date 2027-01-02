internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>

    kernel void doubled(device float* values [[buffer(0)]], uint at [[thread_position_in_grid]]) { values[at] *= 2; }
    kernel void halved(device float* values [[buffer(0)]], uint at [[thread_position_in_grid]]) { values[at] /= 2; }
    kernel void raised(device float* values [[buffer(0)]], uint at [[thread_position_in_grid]]) { values[at] += 1; }

    vertex float4 covering(uint corner [[vertex_id]]) { return float4(corner == 1 ? 3 : -1, corner == 2 ? 3 : -1, 0, 1); }
    fragment float4 white() { return float4(1); }
    """

private struct GrownInk: BitwiseCopyable {
    let red: Float
    let green: Float
    let seed: UInt32
}

private func expectArchiveOfEachRun(on device: any MTLDevice, in folder: URL) async throws {
    let made = ["doubled", "halved"]
    let library = try await device.makeLibrary(source: shaders, options: nil)
    let files = PipelineArchives(folder: folder.appending(component: "archives"), built: nil)
    func archives() throws -> [any MTL4Archive] { try files.load { url in url }.map { url in try device.pipelineArchive(at: url) } }
    try await made.async.forEach { name in
        let run = try PipelineLibrary(library: library, capture: .captureBinaries, lookupArchives: archives())
        _ = try await run.pipeline(for: ComputeRequest(name))
        try await run.flushArchive(to: files)
    }
    let saved = try archives()
    let held = (made + ["raised"]).map { name in
        let function = MTL4LibraryFunctionDescriptor()
        (function.library, function.name) = (library, name)
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = function
        descriptor.options = MTL4PipelineOptions(reflection: PipelineLibrary.bindingReflection)
        return saved.contains { archive in (try? archive.makeComputePipelineState(descriptor: descriptor)) != nil }
    }
    expectNoDifference(held, [true, true, false])
    let retry = try PipelineLibrary(library: library, capture: .captureBinaries)
    _ = try await retry.pipeline(for: ComputeRequest("raised"))
    let destination = folder.appending(component: "retry.metallib")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    await #expect(throws: RenderingError.self) { try await retry.serializeArchive(to: destination) }
    let filesAfterFailure = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let staged = try #require(filesAfterFailure.first { $0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "metallib" })
    let bytes = try Data(contentsOf: staged)
    try #require(!bytes.isEmpty)
    try FileManager.default.removeItem(at: destination)
    try await retry.serializeArchive(to: destination)
    #expect(try Data(contentsOf: destination) == bytes)
    #expect(!FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)))
    _ = try device.pipelineArchive(at: destination)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct PipelineLibraryTests {

    // --- [REQUIREMENTS]

    @Test func aRecordGrownByOneFieldIsRefusedBeforeItsShaderReadsIt() async throws {
        let device = try GPU.current.device
        let source = """
            #include <metal_stdlib>
            struct Ink { float red; float green; };
            kernel void inked(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Ink& ink [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
                output.write(float4(ink.red, ink.green, 0, 1), at);
            }
            """
        let pipeline = try await PipelineLibrary.compiled(from: source, on: device).pipeline(for: ComputeRequest("inked"))
        let bindings = try #require(pipeline.reflection?.bindings)
        #expect(bindings.elementsEqual(pipeline.reflection?.bindings ?? []) { first, second in first === second }, "Metal makes new bindings per read, so no layout is ever found again")
        func bound(_ ink: Pass.Argument) throws(RenderingError) -> ReflectedArguments {
            try ReflectedArguments(bindings.filter { $0.type == .buffer }, arguments: [.buffer(0): ink], stages: .dispatch, device: device)
        }
        #expect(throws: RenderingError.unmet(.recordSize(binding: "ink", host: MemoryLayout<GrownInk>.size, shader: MemoryLayout<SIMD2<Float>>.size))) {
            try bound(.value(GrownInk(red: 1, green: 0, seed: 0), storage: RecordStorage(fields: [.init("red", \.red), .init("green", \.green), .init("seed", \.seed)])))
        }
        _ = try bound(.value(SIMD2<Float>(1, 0)))
    }

    @Test func aFunctionTheLibraryLacksIsNamed() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.pipeline(for: ComputeRequest("missing")) }
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.pipeline(for: ModelRequest("missing")) }
    }

    // --- [REQUESTS]

    @Test func aKernelIsMadeOnceForEachUseAndTakesIndirectCommandsOnlyWhereAsked() async throws {
        let library = try await PipelineLibrary.compiled(from: shaders, on: GPU.current.device)
        let indirect = [false, true, false]
        let pipelines = try await Array(indirect.async.map { enabled in try await library.pipeline(for: ComputeRequest("doubled", supportsIndirectCommands: enabled)) })
        expectNoDifference(pipelines.map(\.supportIndirectCommandBuffers), indirect)
        #expect(pipelines[2] === pipelines[0])
    }

    @Test(arguments: [false, true]) func aDrawIsReusedOnlyWhereItsFormatAndItsBlendingAgree(isSpecialized: Bool) async throws {
        let library = try await PipelineLibrary.compiled(from: shaders, on: GPU.current.device)
        func request(_ attachment: RenderRequest.Attachment) -> RenderRequest { RenderRequest(.vertex("covering"), fragment: "white", attachments: [attachment]) }
        let base = try await library.pipeline(for: request(.unspecialized))
        func pipeline(_ format: MTLPixelFormat = .bgra8Unorm, _ blend: PipelineBlendMode = .premultipliedAlpha) async throws -> any MTLRenderPipelineState {
            try await library.pipeline(for: request(.init(format, blend: blend)), specializing: isSpecialized ? base : nil)
        }
        let first = try await pipeline()
        let others = try await [pipeline(), pipeline(.rgba16Float), pipeline(.bgra8Unorm, .additive)]
        expectNoDifference(others.map { other in other === first }, [true, false, false])
    }

    // --- [ARCHIVES]

    @Test func eachRunAddsThePipelinesItMadeToTheArchivesOfTheRunsBefore() async {
        await #expect(processExitsWith: .success) {
            try await ExitTest.current?.withoutShaderValidation { gpu in
                try await TemporaryFolder.provide(.temporaryDirectory) { folder in try await expectArchiveOfEachRun(on: gpu.device, in: folder.url) }
            }
        }
    }

    @Test(.temporaryFolder, arguments: [Array("no archive".utf8), [], [0xCB, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]] as [[UInt8]]) func anArchiveThatCannotBeReadGoesAndItsPipelinesAreCompiled(
        _ content: [UInt8]
    ) async throws {
        let folder = try TemporaryFolder.current.url
        let device = try GPU.current.device
        let stale = try PipelineArchives(of: .rendering, in: folder, device: device).next()
        try Data(content).write(to: stale)
        let library = try Renderer(device: device, pipelineArchive: folder).pipelineLibrary()
        _ = try await library.pipeline(for: ComputeRequest("rendering_timestamp_primer"))
        #expect(!FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
    }
}
