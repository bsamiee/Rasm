internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class HUDPipelineRegistry {
    struct RetryPolicy: Sendable {
        static let standard = Self()

        var maximumBackoffExponent = 6
        var baseDelayMilliseconds = 125
    }

    enum Entry {
        case compiling(Task<Result<any MTLRenderPipelineState, RenderingError>, Never>)
        case ready(any MTLRenderPipelineState)
        case rejected(RenderingError)
        case coolingDown(RenderingError, attempts: Int, until: ContinuousClock.Instant)

        var pipeline: (any MTLRenderPipelineState)? {
            get throws(RenderingError) {
                switch self {
                case .compiling, .coolingDown: nil
                case .ready(let pipeline): pipeline
                case .rejected(let error): throw error
                }
            }
        }
    }

    private struct Key: Hashable {
        let device: ObjectIdentifier
        let shader: HUDShaderPass
        let pixelFormat: MTLPixelFormat
        let reflection: UInt
    }

    static let shared = HUDPipelineRegistry()
    static let bundle = ShaderBundle(.module, digest: shaderInterfaceDigest)

    @ObservationIgnored var retryPolicy = RetryPolicy.standard
    @ObservationIgnored private var libraries: [ObjectIdentifier: PipelineLibrary] = [:]
    @ObservationIgnored private var entries: [Key: Entry] = [:]
    private(set) var revision = 0

    func entry(for shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice, reflection: MTL4ShaderReflection = []) -> Entry {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: reflection.rawValue)
        return switch entries[key] {
        case .coolingDown(_, let failures, let deadline) where ContinuousClock.now >= deadline: compile(key, device: device, failedAttempts: failures)
        case let entry?: entry
        case nil: compile(key, device: device, failedAttempts: 0)
        }
    }

    func prepare(_ shaders: [HUDShaderPass], pixelFormat: MTLPixelFormat = MetalSurfaceConfiguration().pixels.drawablePixelFormat) {
        switch MTLCreateSystemDefaultDevice() {
        case let device?: shaders.forEach { shader in _ = entry(for: shader, pixelFormat: pixelFormat, device: device) }
        case nil: ()
        }
    }

    private func compile(_ key: Key, device: any MTLDevice, failedAttempts: Int) -> Entry {
        let policy = retryPolicy
        let entry = Entry.compiling(
            Task {
                let result = await Result { () async throws(RenderingError) -> any MTLRenderPipelineState in
                    let library =
                        switch libraries[key.device] {
                        case let cached?: cached
                        case nil: try PipelineLibrary(device: device, bundle: Self.bundle)
                        }
                    libraries[key.device] = library
                    return try await library.renderPipeline(
                        vertexFunction: key.shader.entryPoints.vertex, fragmentFunction: key.shader.entryPoints.fragment, colorPixelFormats: [key.pixelFormat], blendModes: [.premultipliedAlpha],
                        functionConstants: key.shader.functionConstants, reflection: MTL4ShaderReflection(rawValue: key.reflection))
                }
                switch result {
                case .success(let pipeline): entries[key] = .ready(pipeline)
                case .failure(let error) where error.isRetryableHUDCompilationFailure:
                    let failures = min(failedAttempts + 1, policy.maximumBackoffExponent)
                    let deadline = ContinuousClock.now.advanced(by: .milliseconds(policy.baseDelayMilliseconds << failures))
                    entries[key] = .coolingDown(error, attempts: failures, until: deadline)
                    retainRetry(at: deadline)
                case .failure(let error): entries[key] = .rejected(error)
                }
                revision &+= 1
                return result
            })
        entries[key] = entry
        return entry
    }

    private func retainRetry(at deadline: ContinuousClock.Instant) {
        Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                self?.revision &+= 1
            } catch {}
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowSettings.Overlays {
    var shaders: [HUDShaderPass] {
        let menu: [HUDShaderPass] = radial.isHidden ? [] : [.radialMenu]
        let preview: [HUDShaderPass] = zones.visibility == .hidden ? [] : [.zoneQuad(appearance: zones.appearance), .zoneField(appearance: zones.appearance)]
        let border: [HUDShaderPass] = focusBorder.fitsLayer ? [] : [.focusBorder(style: focusBorder.style, glowEnabled: focusBorder.halo > 0)]
        return menu + preview + border
    }
}

extension RenderingError {
    fileprivate var isRetryableHUDCompilationFailure: Bool {
        switch self {
        case .unavailable, .creationFailed, .libraryNotFound, .cancelled: true
        case .pipelineCompilationFailed(_, let error) where error.domain == MTLLibraryErrorDomain:
            switch MTLLibraryError.Code(rawValue: UInt(clamping: error.code)) {
            case .unsupported, .compileFailure, .compileWarning, .functionNotFound: false
            default: true
            }
        case .pipelineCompilationFailed: true
        default: false
        }
    }
}
