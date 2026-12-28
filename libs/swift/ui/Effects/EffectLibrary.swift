internal import Concurrency
internal import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    private enum Filter<Owner> {}

    public static let bundle = ShaderBundle(.module, digest: shaderInterfaceDigest)

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice) throws(RenderingError) -> PipelineLibrary { try Renderer.shared(for: device).pipelineLibrary(bundle: bundle) }

    @concurrent public static func prewarm(
        _ chain: EffectChain, in frame: EffectFrame = EffectFrame(size: CGSize(width: 1, height: 1)), maxConcurrent: Int = ProcessInfo.processInfo.activeProcessorCount
    ) async -> [RenderingError] { await prewarm(passes: chain.inlinePasses(in: frame), maxConcurrent: maxConcurrent) }

    @concurrent public static func prewarm(passes: [InlinePass], maxConcurrent: Int = ProcessInfo.processInfo.activeProcessorCount) async -> [RenderingError] {
        let shaders = passes.compactMap(\.configuration)
        let failures = await shaders.concurrentMap(maxConcurrent: maxConcurrent) { shader, _, usage -> RenderingError? in
            do throws(RenderingError) {
                try RenderingError.checkCancellation()
                try await RenderingError.bridging(as: { .pipelineCompilationFailed(shader.function.name, $0) }) { try await shader.compile(as: usage) }
                return nil
            } catch { return error == .cancelled ? nil : error }
        }
        return failures.compactMap(\.self) + (Task.isCancelled ? [RenderingError.cancelled] : [])
    }

    @concurrent internal static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat) async throws(RenderingError) -> Renderer {
        let renderer = try Renderer.shared(for: device)
        let library = try pipelines.isEmpty ? nil : renderer.pipelineLibrary(bundle: bundle)
        _ = try await pipelines.concurrentMap(maxConcurrent: device.maximumConcurrentCompilationTaskCount) { pipeline async throws(RenderingError) in
            try RenderingError.checkCancellation()
            switch pipeline {
            case .compute(let function, let constants): _ = try await library?.pipeline(for: ComputeRequest(function, constants: constants))
            case .render(let vertex, let fragment, let blend, let constants):
                _ = try await library?.pipeline(for: RenderRequest(.vertex(vertex), fragment: fragment, attachments: [.init(format, blend: blend)], geometryConstants: constants))
            }
        }
        try await renderer.flushPipelineArchive()
        return renderer
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        try pipelineLibrary(on: device).prepared(ComputeRequest(kernel, constants: constants))
    }

    // --- [ENCODING]

    internal static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], constants: FunctionConstants = [:], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: .bundle(bundle), constants: constants, grid: grid)
    }

    internal static func seed(_ function: String, arguments: any MTLBuffer, record: Int = 0, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = []) -> Pass {
        pass(function, textures: textures, buffers: buffers, grid: .indirect(arguments: arguments, offset: record * MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride))
    }

    internal static func filter<Owner>(
        _: Owner.Type, source: any MTLTexture, image: (any MTLTexture)? = nil, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        destinationSpace: PixelColorSpace? = nil, _ passes: (_ input: any MTLTexture, _ output: any MTLTexture, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source, image].compactMap(\.self))
        let color = context.destination.stored(in: source.pixelFormat)
        let target = (destinationSpace ?? context.destination).stored(in: destination.pixelFormat)
        let (width, height, isEncoded) = (source.width, source.height, color != color.linear)
        let needsEncoding = target != color.linear || !isEncoded && StorageIdentity.overlaps(source, destination)
        let isWide = [source, destination].contains { texture in texture.pixelFormat.working == .rgba32Float }
        let format: MTLPixelFormat = isWide && source.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        let linear = try session.resources(of: Filter<Owner>.self, for: (width, height, format, isEncoded, needsEncoding), in: graph) { allocator throws(RenderingError) in
            (
                input: isEncoded ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Light.Source") : nil,
                output: needsEncoding ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Light.Filtered") : nil
            )
        }
        func converted(_ source: any MTLTexture, into target: any MTLTexture, from: PixelColorSpace, to: PixelColorSpace) throws(RenderingError) -> [Pass] {
            try ImagePresentation.copy(source, into: target, color: .init(from: metal_pixel_encoding(space: from), to: metal_pixel_encoding(space: to)))
        }
        let imported = try linear.input.map { texture throws(RenderingError) in try converted(source, into: texture, from: color, to: color.linear) } ?? []
        let presented = try linear.output.map { texture throws(RenderingError) in try converted(texture, into: destination, from: color.linear, to: target) } ?? []
        try encode(imported + passes(linear.input ?? source, linear.output ?? destination, &graph) + presented, into: &graph)
    }

    internal static func encode(_ passes: [Pass], into graph: inout PassGraph, label: String? = nil, retiring seeds: (any MTLBuffer)? = nil) throws(RenderingError) {
        let owner = try pipelineLibrary(on: graph.commandQueue.device)
        let retirements = seeds.map { arguments in
            stride(from: 0, to: arguments.length, by: MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride).map { offset in
                Pass.fill(arguments, range: offset..<(offset + 3 * MemoryLayout<UInt32>.stride), value: 0)
            }
        }
        try graph.encode(passes + (retirements ?? []), using: owner, label: label)
    }
}
