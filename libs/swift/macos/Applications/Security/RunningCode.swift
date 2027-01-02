public import Darwin
internal import Encoding
public import Foundation
public import LightweightCodeRequirements
public import Processes
public import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum RunningCode: Hashable, Sendable {
    public struct State: Equatable, Sendable {
        public let status: SecCodeStatus?
        public let location: URL
    }

    case execution(audit_token_t)
    case process(ProcessInstance)

    public init(peerOf socket: FileDescriptor) throws(SecurityError) { self = try .execution(SecurityError.catching { try audit_token_t(peerOf: socket) }) }

    public static func current() throws(SecurityError) -> Self { try .execution(SecurityError.catching { try audit_token_t.current() }) }
}

extension RunningCode {

    // --- [KERNEL]

    private func openTask() throws(SecurityError) -> SecTask {
        let token =
            switch self {
            case .execution(let token): token
            case .process(let process): try SecurityError.catching { try process.auditToken() }
            }
        return try SecurityError.require(SecTaskCreateWithAuditToken(nil, token), or: .system(.noMemory))
    }

    public func signingIdentifier() throws(SecurityError) -> String? {
        let task = try openTask()
        return try obtain { unsafe SecTaskCopySigningIdentifier(task, $0) } as String?
    }

    public func entitlements(_ keys: [String]) throws(SecurityError) -> CodeSignature.Entitlements {
        let task = try openTask()
        return try CodeSignature.Entitlements(SecurityError.require(obtain { unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, $0) }, or: .invalidData))
    }

    public func satisfies(_ requirement: ProcessCodeRequirement) throws(SecurityError) -> Bool {
        do throws(SecurityError) {
            let task = try openTask()
            return try SecurityError.catching { try SecTaskValidateForRequirement(task: task, requirement: requirement) }
        } catch .system(.noSuchProcess), .constraint(.taskIsNoLongerValid) { return false }
    }

    // --- [CODE]

    public func state() async throws(SecurityError) -> State {
        try await withCode { code throws(SecurityError) in
            let running = unsafe unsafeBitCast(code, to: SecStaticCode.self)
            let status: UInt32? = try running.signingInformation(SecCSFlags(rawValue: kSecCSDynamicInformation)).securityAttribute(kSecCodeInfoStatus)
            return try State(status: status.map(SecCodeStatus.init(rawValue:)), location: running.location)
        }
    }

    public func signature(flags: SecCSFlags = []) async throws(SecurityError) -> CodeSignature? {
        try await withCode { code throws(SecurityError) in try CodeSignature(reading: Self.onDisk(code), flags: flags) }
    }

    @discardableResult public func validate(against requirement: CodeRequirement? = nil, flags: SecCSFlags = .strictValidate) async throws(SecurityError) -> CodeSignature {
        try await withCode { code throws(SecurityError) in
            let compiled = try requirement?.compiled
            return try CodeSignature(validated: Self.onDisk(code), reported { unsafe SecCodeCheckValidityWithErrors(code, flags, compiled, $0) }, flags: flags)
        }
    }

    public func matchesStaticCode() async throws(SecurityError) -> Bool {
        try await withCode { code throws(SecurityError) in
            switch reported({ unsafe SecCodeCheckValidityWithErrors(code, .strictValidate, nil, $0) }) {
            case (errSecSuccess, _): true
            case (errSecCSStaticCodeChanged, _): false
            case (let status, let error): throw SecurityError(status, cause: error)
            }
        }
    }

    public func satisfies(_ requirement: ProcessCodeRequirement, flags: SecCSFlags) async throws(SecurityError) -> Bool {
        do throws(SecurityError) {
            return try await withCode { code throws(SecurityError) in try SecCodeCheckValidityWithProcessRequirement(code: code, flags: flags, requirement: requirement).isMatched }
        } catch .system(.noSuchProcess) { return false }
    }

    private static func onDisk(_ code: SecCode) throws(SecurityError) -> SecStaticCode { try copy { unsafe SecCodeCopyStaticCode(code, [], $0) } }

    private static func running(_ attributes: [CFString: Any]) throws(SecurityError) -> SecCode { try copy { unsafe SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], $0) } }

    public func withCode<Value: Sendable>(_ body: @Sendable (SecCode) throws(SecurityError) -> Value) async throws(SecurityError) -> Value {
        try await blocking { () throws(SecurityError) in
            switch self {
            case .execution(let token): return try body(Self.running([kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }]))
            case .process(let process):
                let guest = try process.read(mapping: SecurityError.system) { () throws(SecurityError) in try Self.running([kSecGuestAttributePid: process.pid]) }
                return try process.read(mapping: SecurityError.system) { () throws(SecurityError) in try body(guest) }
            }
        }
    }
}
