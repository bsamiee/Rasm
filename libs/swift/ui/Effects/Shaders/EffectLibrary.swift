internal import CoreGraphics
public import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SwiftUI
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    private struct PipelineKey: Hashable {
        let device: ObjectIdentifier
        let functions: [String]
        let constants: FunctionConstants
        let pixelFormat: MTLPixelFormat
    }

    fileprivate final class Compilation<Value: Sendable>: Sendable { let result = Mutex<Value?>(nil) }

    // --- [STATE]

    internal static let bundle = Bundle.module
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle)
    private static let compilers = Mutex<[ObjectIdentifier: Compilation<(library: any MTLLibrary, compiler: any MTL4Compiler)>]>([:])
    private static let computePipelines = Mutex<[PipelineKey: Compilation<any MTLComputePipelineState>]>([:])
    private static let renderPipelines = Mutex<[PipelineKey: Compilation<any MTLRenderPipelineState>]>([:])

    // --- [PIPELINES]

    internal static func stitchableDescriptors(image: Image) -> [(shader: Shader, usage: Shader.UsageType)] {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let gainMap: FinishingGainMap =
            switch Result(catching: { () throws(FinishingGainMap.MetadataError) in try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: .one, headroom: 1...4) }) {
            case .success(let map): map
            case .failure(let error): preconditionFailure("Invalid prewarm gain map: \(error)")
            }
        let antialiasing = FinishingAntialiasing(encoding: .displayEncoded)
        let engraving = FinishingEngraving(spacing: 3, primaryAngle: .zero, crossAngle: .degrees(60), bend: 0.1, ink: .black, paper: .white)
        let region = SurfaceRegion(bounds.insetBy(dx: 10, dy: 10), radius: 6)
        let paired: [ImageTransition] = [
            .linearCrossfade(), .mapWipe(.noise()), .containerMorph(from: region.frame, to: bounds), .displaceCrossfade(), .crossZoom(), .whipPan(), .pageCurl(), .tileFlip(), .panelFold()
        ]
        let effects: [any InlineSurfaceEffect] =
            [
                BackgroundEffect.colorField(points: [.init(position: SIMD2(0.5, 0.5), color: .blue)], falloff: 4),
                BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.linear(start: .leading, end: .trailing))), BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.image(image))),
                FinishingEffect.gainMap(image, gainMap, displayHeadroom: 2), FinishingEffect.lightLeak(.init(color: .yellow)), FinishingEffect.deband(.init()),
                FinishingEffect.edgeAntialias(antialiasing), FinishingEffect.edgeAntialias(antialiasing, protection: image), FinishingEffect.lineEngraving(engraving),
                FinishingEffect.lineEngraving(engraving, relief: .height(image)), FlutedGlassEffect(pitch: 12, depth: 4), MaterialEffect(pattern: .lit()),
                MaterialEffect(pattern: .lit()).masked(by: CoverageField(.image(image))), InterfaceEffect.controlMerge([.init(region)]), InterfaceEffect.mergedContent([region]),
                InterfaceEffect.pointerLight(.init(at: CGPoint(x: 80, y: 60))), InterfaceEffect.contrastVeil(text: .white), InterfaceEffect.contrastVeil(text: .white, luminance: image),
                InterfaceEffect.spotlight([region]), InterfaceEffect.spotlight([region], source: .layer), InterfaceEffect.selectionAnts(distance: image, range: 16), InterfaceEffect.voiceOrb(.init()),
                InterfaceEffect.pixelLoupe(center: CGPoint(x: 80, y: 60), zoom: 2), InterfaceEffect.liquidLevel(value: 0.5), InterfaceEffect.holdFill(progress: 0.5, press: CGPoint(x: 80, y: 60)),
                InterfaceEffect.scanReveal(progress: 0.5, analysis: image), IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
                GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25), RadialGaugeEffect(value: 0.4, range: 0...1, width: 6, ramp: [.white]),
                ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red])
            ] + paired.flatMap { transition in [transition.frame(at: 0.5), transition.frame(at: 0.5, to: image)] }
        return EffectShaderID.allCases.map { ($0.zeroed, $0.traits.usage) }
            + effects.map { effect in
                let native = effect.inlinePass(in: bounds.size, context: .idle, budget: .full).configuration
                return (native.shader, native.usage)
            }
    }

    public static func prewarm() async -> [DomainError<MetalPipelineReason>] {
        await withTaskGroup(of: DomainError<MetalPipelineReason>?.self) { group in
            stitchableDescriptors(image: Image(systemName: "square.fill")).forEach { shader, usage in
                group.addTask {
                    switch await Result(catching: { try await shader.compile(as: usage) }) {
                    case .failure(let error):
                        let name = shader.function.name
                        return DomainError(subject: name, reason: .pipelineCompilationFailed(name, error as NSError))
                    case .success: return nil
                    }
                }
            }
            return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
        }
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        try pipeline([kernel], constants: constants, pixelFormat: .invalid, device: device, in: computePipelines) { compiler, functions in
            let descriptor = MTL4ComputePipelineDescriptor()
            descriptor.label = kernel
            descriptor.computeFunctionDescriptor = functions[0]
            return try compiler.makeComputePipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
    }

    internal static func additivePipeline(
        vertex: String, fragment: String, pixelFormat: MTLPixelFormat, device: any MTLDevice, constants: FunctionConstants = [:]
    ) throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        try pipeline([vertex, fragment], constants: constants, pixelFormat: pixelFormat, device: device, in: renderPipelines) { compiler, functions in
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.label = "\(vertex)+\(fragment)"
            descriptor.vertexFunctionDescriptor = functions[0]
            descriptor.fragmentFunctionDescriptor = functions[1]
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            PipelineBlendMode.additive.apply(to: descriptor.colorAttachments[0])
            return try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
    }

    private static func pipeline<State: Sendable>(
        _ names: [String], constants: FunctionConstants, pixelFormat: MTLPixelFormat, device: any MTLDevice, in states: borrowing Mutex<[PipelineKey: Compilation<State>]>,
        compile: (any MTL4Compiler, [MTL4FunctionDescriptor]) throws -> State
    ) throws(DomainError<MetalPipelineReason>) -> State {
        let key = PipelineKey(device: ObjectIdentifier(device), functions: names, constants: constants, pixelFormat: pixelFormat)
        return try states.value(for: key) { () throws(DomainError<MetalPipelineReason>) in
            let (library, compiler) = try compilers.value(for: key.device) { () throws(DomainError<MetalPipelineReason>) in
                let library = try PipelineLibrary.loadEffectsLibrary(device: device)
                let compiler = try DomainError<MetalPipelineReason>.catching(subject: "Effects.MTL4Compiler", as: { (error: any Error) in .resourceCreationFailed(error.localizedDescription) }) {
                    try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
                }
                return (library, compiler)
            }
            let functions = names.enumerated().map { index, name -> MTL4FunctionDescriptor in
                let function = MTL4LibraryFunctionDescriptor()
                function.library = library
                function.name = name
                let descriptor: MTL4FunctionDescriptor
                switch index {
                case 0 where !constants.isEmpty:
                    let specialized = MTL4SpecializedFunctionDescriptor()
                    specialized.functionDescriptor = function
                    specialized.constantValues = constants.makeMTLFunctionConstantValues()
                    descriptor = specialized
                default: descriptor = function
                }
                return descriptor
            }
            let name = names.joined(separator: "+")
            return try DomainError<MetalPipelineReason>.catching(subject: name, as: { (error: any Error) in .pipelineCompilationFailed(name, error as NSError) }) { try compile(compiler, functions) }
        }
    }

    // --- [DISPATCH]

    internal static func dispatchCompute(
        label: String, uniforms: some BitwiseCopyable, steps: [(kernel: String, source: (any MTLTexture)?, destination: any MTLTexture)], into graph: inout PassGraph,
        constants: FunctionConstants = [:]
    ) throws(DomainError<MetalPipelineReason>) {
        let arguments = try graph.scratch.allocate(uniforms)
        let dispatches = try steps.map { step throws(DomainError<MetalPipelineReason>) in
            (
                pipeline: try computePipeline(step.kernel, device: step.destination.device, constants: constants),
                table: try graph.argumentTable(buffers: [.buffer(arguments.buffer, offset: arguments.offset)], textures: [step.destination] + [step.source].compactMap(\.self)),
                threads: MTLSize(width: step.destination.width, height: step.destination.height, depth: 1)
            )
        }
        let usages =
            steps.map { step in PassResourceUsage(resource: step.destination, access: .write(stages: .dispatch)) }
            + steps.compactMap(\.source).map { source in PassResourceUsage(resource: source, access: .read(stages: .dispatch)) }
        try graph.computePass(label: label, usages: usages) { scope in
            dispatches.enumerated().forEach { index, dispatch in
                let (pipeline, table, threads) = dispatch
                switch index {
                case 0: break
                default: scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
                }
                let width = pipeline.threadExecutionWidth
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(threads, threadsPerThreadgroup: MTLSize(width: width, height: pipeline.maxTotalThreadsPerThreadgroup / width, depth: 1))
            }
        }
    }
}

extension Mutex {
    fileprivate borrowing func value<Key: Hashable & Sendable, Stored: Sendable, Failure: Error>(for key: Key, make: () throws(Failure) -> Stored) throws(Failure) -> Stored
    where Value == [Key: EffectLibrary.Compilation<Stored>] {
        let entry = withLock { entries in
            switch entries[key] {
            case let entry?: return entry
            case nil:
                let entry = EffectLibrary.Compilation<Stored>()
                entries[key] = entry
                return entry
            }
        }
        return try entry.result.withLock { entry throws(Failure) in
            switch entry {
            case let value?: return value
            case nil:
                let value = try make()
                entry = value
                return value
            }
        }
    }
}
