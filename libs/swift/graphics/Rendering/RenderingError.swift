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
    case suspended(for: Duration)
    case unmet(Requirement)
    case refused(Refusal)
    case captureFailed(NSError)
    case renderFailed(NSError?)
    case operationFailed(scheduling_status, NSError?)
    indirect case partialDelivery([URL], cause: RenderingError)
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
        case denoiser
        case materials
        case simulation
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
        public let row: Int?
        public let value: Double?
        public let description: String

        public init(_ reason: Reason, at place: String? = nil, row: Int? = nil, value: Double? = nil, stating description: String) {
            self.reason = reason
            self.place = place
            self.row = row
            self.value = value
            self.description = description
        }

        public var approvedAt: Date? { reason == .approved ? value.map(Date.init(timeIntervalSince1970:)) : nil }

        func under(_ place: String, row index: Int? = nil) -> Self {
            let inner = self.place ?? ""
            let isPlaced = place.isEmpty || inner == place || [place + ".", place + "[", Field.section + "."].contains { start in inner.hasPrefix(start) }
            return Self(reason, at: isPlaced ? self.place : RecordLayout.joined(place, inner), row: row ?? index, value: value, stating: description)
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
        case measuredField(String)
        case bindingReflection
        case rayTracing
        case deviceFamily(MTLGPUFamily)
        case gainRange
        case headroom(ClosedRange<Float>)
        case parameters
    }
}

extension RenderingError {
    public var gpuFault: GPUFault? {
        switch self {
        case .submissionFailed(_, let error): GPUFault(error)
        case .renderTimedOut, .operationFailed(.timed_out, _): .timedOut
        case .operationFailed(.interrupted, let error): error.flatMap { GPUFault(recognizing: $0) } ?? .displaced
        case .operationFailed(_, let error?), .renderFailed(let error?): GPUFault(recognizing: error)
        case .partialDelivery(_, let cause): cause.gpuFault
        default: nil
        }
    }

    public var refusal: Refusal? {
        switch self {
        case .refused(let refusal): refusal
        case .partialDelivery(_, let cause): cause.refusal
        case .operationFailed(let status, let error?): Refusal(status, error)
        default: nil
        }
    }

    public var refusesResubmission: Bool {
        switch (self, gpuFault) {
        case (.partialDelivery, _), (.refused, _): true
        case (.operationFailed, _) where refusal != nil: true
        case (_, .internal?), (_, .timedOut?), (_, .invalidAccess?), (_, .refused?): true
        case (_, .displaced?), (_, .outOfMemory?), (_, nil): false
        }
    }

    @unsafe package static func settling<Report>(_ call: (UnsafeMutablePointer<Report?>) -> scheduling_status, as failure: (scheduling_status, Report) -> Self) throws(Self) {
        var report: Report?
        let status = unsafe call(&report)
        let reported = report.map { report in failure(status, report) }
        switch status {
        case .done: ()
        case .cancelled: throw .cancelled
        default: throw reported ?? .operationFailed(status, nil)
        }
    }

    @unsafe package static func settling(_ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(Self) {
        try unsafe settling(call) { status, error in unsafe .operationFailed(status, Unmanaged<NSError>.fromOpaque(error).takeRetainedValue()) }
    }

    @unsafe package static func made<Handle>(_ resource: Resource, _ call: (UnsafeMutablePointer<Handle?>) throws(Self) -> Void) throws(Self) -> Handle {
        var made: Handle?
        try unsafe call(&made)
        return try require(made, or: .unavailable(resource))
    }

    @unsafe package static func written(_ write: (UnsafeMutablePointer<scheduling_refusal>) -> Int) throws(Self) -> Int {
        var refusal = unsafe scheduling_refusal()
        return switch unsafe write(&refusal) {
        case 0: throw unsafe Self(refusal)
        case let count: count
        }
    }

    package static func unreadable(_ url: URL?, as kind: String = "a picture") -> Self {
        let reason: Refusal.Reason = url.map { url in FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) } == false ? .missing : .malformed
        return .refused(Refusal(reason, stating: "\(url?.lastPathComponent ?? "The data") cannot be read as \(kind)"))
    }

    package static func unwritten(_ error: NSError?) -> Self { .operationFailed(.failed, error) }

    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Self, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? reason(error as NSError) }
    }

    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Self, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw error as? Self ?? reason(error as NSError) }
    }

    package static func require(_ valid: Bool, _ requirement: @autoclosure () -> Requirement) throws(Self) { try require(valid, .unmet(requirement())) }

    package static func require(_ holds: Bool, _ reason: Refusal.Reason, at place: String? = nil, stating description: @autoclosure () -> String) throws(Self) {
        try require(holds, .refused(Refusal(reason, at: place, stating: description())))
    }

    package static func require(none refusals: some Collection<Refusal>) throws(Self) { try refusals.first.map(Self.refused)?.raise() }

    package static func requireCompatible(_ inputs: [any MTLTexture], _ target: any MTLTexture, type: MTLTextureType = .type2D) throws(Self) {
        try require(target.textureType == type && inputs.allSatisfy { $0.textureType == type }, .textureType(type))
        try require(inputs.allSatisfy { input in input.device === target.device }, .sameDevice)
    }

    package static func requireMatchingExtent(_ inputs: [any MTLTexture], _ target: any MTLTexture, sampling tables: [any MTLTexture] = [], type: MTLTextureType = .type2D) throws(Self) {
        try requireCompatible(inputs + tables, target, type: type)
        try require(
            inputs.allSatisfy { input in input.width == target.width && input.height == target.height && input.depth == target.depth && input.arrayLength == target.arrayLength }, .matchingExtent)
    }

    package static func requireDisjoint(_ inputs: [any MTLTexture], from target: any MTLTexture) throws(Self) {
        try require(!inputs.contains { StorageIdentity.overlaps($0, target) }, .disjointStorage)
    }
}

extension RenderingError.Refusal.Reason {
    package init?(_ status: scheduling_status) {
        switch status {
        case .invalid: self = .invalid
        case .missing: self = .missing
        case .unsupported: self = .unsupported
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger {
    package init(whole number: Int, at place: String) throws(RenderingError) {
        let limits = Double(Self.min)...Double(Self.max)
        self = try RenderingError.require(Self(exactly: number), or: .refused(.init(.outside(limits), at: place, value: Double(exactly: number), stating: "\(place) takes no \(number)")))
    }
}

extension Optional {
    func value<Failure: Error>(orMaking make: () throws(Failure) -> Wrapped) throws(Failure) -> Wrapped {
        switch self {
        case let value?: value
        case nil: try make()
        }
    }

    func bindings(_ path: (Wrapped) -> [any MTLBinding]) throws(RenderingError) -> [any MTLBinding] {
        switch self {
        case let reflection?: path(reflection)
        case nil: throw .unmet(.bindingReflection)
        }
    }
}

extension RenderingError.Refusal {
    package init(_ number: Double, outside limits: ClosedRange<Double>, at place: String, titled title: String, row: Int? = nil) {
        self.init(.number(number), outside: limits, at: place, titled: title, row: row)
    }

    init(_ number: JSONValue, outside limits: ClosedRange<Double>, at place: String, titled title: String, row: Int? = nil, integers: ClosedRange<Int128>? = nil) {
        let first = integers.map { bounds in String(bounds.lowerBound) } ?? JSONValue.stated(limits.lowerBound).text
        let last = integers.map { bounds in String(bounds.upperBound) } ?? JSONValue.stated(limits.upperBound).text
        let range =
            switch (limits.lowerBound > -Double(Float.greatestFiniteMagnitude), limits.upperBound < Double(Float.greatestFiniteMagnitude)) {
            case (true, true): "\(first) to \(last)"
            case (true, false): "\(first) or more"
            case (false, _): "\(last) or less"
            }
        let stated: JSONValue =
            switch number {
            case .number(let value): .stated(value)
            default: number
            }
        self.init(.outside(limits), at: place, row: row, value: Double(exactly: number), stating: "\(title) is \(stated.text), and takes \(range)")
    }

    fileprivate init?(_ status: scheduling_status, _ error: NSError) {
        let details = error.userInfo
        switch (details[SCHEDULING_ERROR_CONTROL_KEY] as? String, details[SCHEDULING_ERROR_ROW_KEY] as? Int) {
        case (let control?, let row):
            let least = details[SCHEDULING_ERROR_LEAST_KEY] as? Double
            let most = details[SCHEDULING_ERROR_MOST_KEY] as? Double
            let limits = (least ?? -.infinity, most ?? .infinity)
            let reason: Reason =
                switch (least, most) {
                case (nil, nil): Reason(status) ?? .invalid
                default: limits.0 <= limits.1 ? .outside(limits.0...limits.1) : .invalid
                }
            self.init(reason, at: row.map { row in "\(control)[\(row)]" } ?? control, row: row, value: details[SCHEDULING_ERROR_VALUE_KEY] as? Double, stating: error.localizedDescription)
        case (nil, _): return nil
        }
    }
}
