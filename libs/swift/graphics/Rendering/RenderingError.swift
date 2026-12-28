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
    case renderTimedOut(Duration)
    case renderStalled(NSError)
    case suspended(for: Duration)
    case unmet(Requirement)
    case refused(Refusal)
    case captureFailed(NSError)
    case colorSpaceUnavailable(String)
    case unreadableImage(URL?)
    case renderFailed(NSError?)
    case exportFailed(NSError?)
    case auxiliaryDataRejected(String)
    case denoisingFailed(DenoiseFailure, NSError?)
    case cancelled

    @CaseDescription public enum DenoiseFailure: Equatable, Sendable {
        case invalidRequest
        case unsupportedHardware
        case outOfMemory
        case timedOut
        case executionFailed
    }

    @CaseDescription public enum Resource: Equatable, Sendable {
        case device
        case commandQueue
        case commandAllocator(Int)
        case commandBuffer(Int)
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
        case frameInterpolator
        case denoiser
        case materials
        case plan
        case heap(bytes: Int)
        case buffer(bytes: Int)
        case texture(width: Int, height: Int)
        case textureCache(CVReturn)
        case bitmapContext(width: Int, height: Int)
    }

    public struct Refusal: CustomStringConvertible, Equatable, Sendable {
        @CaseDescription public enum Reason: Equatable, Sendable {
            case malformed
            case absent
            case unknown
            case unfit
            case outside(ClosedRange<Double>)
            case repeated
            case circular
            case approved
            case invalid
            case unsupported
            case missing
        }

        public let reason: Reason
        public let place: String?
        public let description: String

        public init(_ reason: Reason, at place: String? = nil, stating description: String) {
            self.reason = reason
            self.place = place
            self.description = description
        }
    }

    @CaseDescription public enum Requirement: Equatable, Sendable {
        case sameDevice
        case sameLibrary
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
        case workingSet(bytes: Int, limit: Int)
        case encoderStages(MTLStages)
        case binding(name: String, index: Int)
        case argument(Pass.Binding)
        case recordSize(binding: String, host: Int, shader: Int)
        case recordField(binding: String, host: String?, shader: String, offset: Int)
        case shaderLayout(host: String?, library: [String])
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
        case .renderTimedOut: .timedOut
        default: nil
        }
    }

    public var refusesResubmission: Bool {
        switch (self, gpuFault) {
        case (.renderStalled, _), (.refused, _), (_, .internal?), (_, .timedOut?), (_, .invalidAccess?), (_, .refused?): true
        case (_, .displaced?), (_, .outOfMemory?), (_, nil): false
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

    package static func requireCompatible(_ inputs: [any MTLTexture], _ target: any MTLTexture, type: MTLTextureType = .type2D) throws(Self) {
        try require(target.textureType == type && inputs.allSatisfy { $0.textureType == type }, .textureType(type))
        try require(inputs.allSatisfy { input in input.device === target.device }, .sameDevice)
    }

    package static func requireMatchingExtent(_ inputs: [any MTLTexture], _ target: any MTLTexture, sampling tables: [any MTLTexture] = [], type: MTLTextureType = .type2D) throws(Self) {
        try requireCompatible(inputs + tables, target, type: type)
        try require(inputs.allSatisfy { input in input.width == target.width && input.height == target.height && input.arrayLength == target.arrayLength }, .matchingExtent)
    }

    package static func requireDisjoint(_ inputs: [any MTLTexture], from target: any MTLTexture) throws(Self) {
        try require(!inputs.contains { StorageIdentity.overlaps($0, target) }, .disjointStorage)
    }
}
