public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
public import Metal
public import SchedulingLayout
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
    case renderFailed(NSError?)
    case operationFailed(scheduling_status, NSError?)
    case cancelled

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
        case bitmapContext(width: Int, height: Int)
        case colorSpace(String)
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
        case metalFX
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

    public var refusal: Refusal? {
        switch self {
        case .refused(let refusal): refusal
        case .operationFailed(let status, let error?): Refusal(status, error)
        default: nil
        }
    }

    public var refusesResubmission: Bool {
        switch (self, gpuFault) {
        case _ where refusal != nil: true
        case (.renderStalled, _), (.operationFailed(.timed_out, _), _), (_, .internal?), (_, .timedOut?), (_, .invalidAccess?), (_, .refused?): true
        case (_, .displaced?), (_, .outOfMemory?), (_, nil): false
        }
    }

    @unsafe package static func settling(_ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(Self) {
        var reported: UnsafeMutableRawPointer?
        let status = unsafe call(&reported)
        let error = unsafe reported.map { error in unsafe Unmanaged<NSError>.fromOpaque(error).takeRetainedValue() }
        switch status {
        case .done: ()
        case .cancelled: throw .cancelled
        default: throw .operationFailed(status, error)
        }
    }

    package static func unreadable(_ url: URL?, as kind: String = "a picture") -> Self {
        let reason: Refusal.Reason = url.map { url in (try? url.checkResourceIsReachable()) == true } == false ? .missing : .malformed
        return .refused(Refusal(reason, stating: "\(url?.lastPathComponent ?? "The data") cannot be read as \(kind)"))
    }

    package static func unwritten(_ error: NSError?) -> Self { .operationFailed(.failed, error) }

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

    package static func require(_ holds: Bool, _ reason: Refusal.Reason, at place: String? = nil, stating description: @autoclosure () -> String) throws(Self) {
        switch holds {
        case true: ()
        case false: throw .refused(Refusal(reason, at: place, stating: description()))
        }
    }

    package static func require(none refusals: some Collection<Refusal>) throws(Self) {
        switch refusals.first {
        case let refusal?: throw .refused(refusal)
        case nil: ()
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

extension RenderingError.Refusal {
    package init(_ number: Double, outside limits: ClosedRange<Double>, at place: String, titled title: String) {
        let text = { (number: Double) in Int64(exactly: number).map { whole in String(whole) } ?? number.description }
        let range =
            switch (limits.lowerBound > -Double(Float.greatestFiniteMagnitude), limits.upperBound < Double(Float.greatestFiniteMagnitude)) {
            case (true, true): "\(text(limits.lowerBound)) to \(text(limits.upperBound))"
            case (true, false): "\(text(limits.lowerBound)) or more"
            case (false, _): "\(text(limits.upperBound)) or less"
            }
        self.init(.outside(limits), at: place, stating: "\(title) is \(text(number)), and takes \(range)")
    }

    fileprivate init?(_ status: scheduling_status, _ error: NSError) {
        let details = error.userInfo
        let reason: Reason =
            switch (details[SCHEDULING_ERROR_LEAST_KEY] as? Double, details[SCHEDULING_ERROR_MOST_KEY] as? Double) {
            case (let least?, let most): .outside(least...max(least, most ?? .infinity))
            case (nil, let most?): .outside(-.infinity...most)
            case (nil, nil) where status == .missing: .missing
            case (nil, nil) where status == .unsupported: .unsupported
            case (nil, nil): .invalid
            }
        switch (details[SCHEDULING_ERROR_CONTROL_KEY] as? String, details[SCHEDULING_ERROR_ROW_KEY] as? Int) {
        case (let control?, let row): self.init(reason, at: row.map { row in "\(control)[\(row)]" } ?? control, stating: error.localizedDescription)
        case (nil, _): return nil
        }
    }
}
