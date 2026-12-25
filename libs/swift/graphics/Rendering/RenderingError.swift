public import CasePaths
public import Concurrency
public import CoreVideo
public import Encoding
public import Foundation
public import Metal
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum RenderingError: CancellableError, Equatable {
    case metal4Unsupported
    case unavailable(Resource)
    case creationFailed(Resource, NSError)
    case libraryNotFound(URL, NSError)
    case functionNotFound([String])
    case pipelineCompilationFailed(String, NSError)
    case archiveSerializationFailed(URL, NSError)
    case submissionFailed(GPUCommitMetrics.ID, NSError)
    case dependencyTimedOut(UInt64)
    case ringFaulted(GPUCommitMetrics.ID)
    case suspended(for: Duration)
    case unmet(Requirement)
    case captureUnsupported(MTLCaptureDestination)
    case captureFailed(NSError)
    case colorSpaceUnavailable(PixelColorSpace)
    case unreadableImage(URL?)
    case renderFailed(NSError?)
    case exportFailed(NSError?)
    case auxiliaryDataRejected(AuxiliaryImageKind)
    case denoisingFailed(DenoiseFailure, NSError?)
    case cancelled

    @CaseDescription public enum DenoiseFailure: Equatable, Sendable {
        case invalidRequest
        case unsupportedHardware
        case outOfMemory
        case executionFailed
    }

    @CaseDescription public enum Resource: Equatable, Sendable {
        case device
        case commandQueue
        case commandAllocator(Int)
        case commandBuffer(Int)
        case sharedEvent
        case fence
        case renderEncoder
        case computeEncoder
        case machineLearningEncoder
        case argumentTable
        case residencySet
        case counterHeap
        case compiler
        case pipelineArchive
        case pipelineSerializer
        case visibleFunctionTable
        case accelerationStructure
        case depthStencilState
        case spatialScaler
        case temporalScaler
        case denoiser
        case heap(bytes: Int)
        case buffer(bytes: Int)
        case texture(width: Int, height: Int)
        case textureCache(CVReturn)
        case bitmapContext(width: Int, height: Int)
    }

    @CaseDescription public enum Requirement: Equatable, Sendable {
        case sameDevice
        case sameRing
        case sameQueue
        case exclusiveFrame
        case requiredInput
        case matchingExtent
        case region
        case disjointStorage
        case textureType(MTLTextureType)
        case pixelFormat(MTLPixelFormat)
        case textureUsage(MTLTextureUsage)
        case storageMode(MTLStorageMode)
        case sampleCount(Int)
        case capacity(Int, limit: Int)
        case encoderStages(MTLStages)
        case binding(name: String, index: Int)
        case argument(Pass.Binding)
        case functionConstant(Int)
        case preparedPipeline(String)
        case bindingReflection
        case rayTracing
        case deviceFamily(MTLGPUFamily)
        case framebufferAccess
        case metalFX
        case effectCase
        case gainRange
        case headroom(ClosedRange<Float>)
        case parameters
    }
}

extension RenderingError {
    public var gpuFault: GPUFault? {
        switch self {
        case .submissionFailed(_, let error): GPUFault(error)
        default: nil
        }
    }

    public var refusesResubmission: Bool {
        switch gpuFault {
        case .displaced?, .outOfMemory?, nil: false
        case .internal?, .timedOut?, .invalidAccess?, .refused?: true
        }
    }

    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Self, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? reason(error as NSError) }
    }

    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Self, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw error as? Self ?? reason(error as NSError) }
    }

    package static func require(_ valid: Bool, _ requirement: @autoclosure () -> Requirement) throws(Self) {
        switch valid {
        case true: ()
        case false: throw .unmet(requirement())
        }
    }
}

extension RenderingError {
    private enum RepeatableFault: Int {
        case innocentVictim = 5
        case outOfMemory = 8
    }

    public var refusesResubmission: Bool {
        switch self {
        case .submissionFailed(_, let error): !Self.permitsRepetition(of: error)
        default: false
        }
    }

    private static func permitsRepetition(of error: NSError, depth: Int = 0) -> Bool {
        let causes = error.underlyingErrors
        return switch (error.domain, depth) {
        case ("IOGPUCommandQueueErrorDomain", _): RepeatableFault(rawValue: error.code) != nil
        case (_, 4...): false
        case _ where causes.isEmpty: (error as? MTL4CommandQueueError)?.code == .outOfMemory
        default: causes.allSatisfy { cause in permitsRepetition(of: cause as NSError, depth: depth + 1) }
        }
    }
}
