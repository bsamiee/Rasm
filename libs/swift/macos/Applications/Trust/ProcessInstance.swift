internal import CasePathsCore
internal import Darwin
internal import Encoding
public import Foundation
public import LightweightCodeRequirements
public import Processes
public import Security
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ProcessInstance {
    public struct RunningCode: Equatable, Sendable {
        public let identifier: String?
        public let status: SecCodeStatus?
        public let location: URL
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {

    // --- [KERNEL]

    public func entitlements(_ keys: [String]) throws(ApplicationError) -> CodeSignature.Entitlements {
        try withTask { task throws(ApplicationError) in try CodeSignature.Entitlements(obtain { unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, $0) }) }
    }

    public func satisfies(_ requirement: ProcessCodeRequirement) throws(ApplicationError) -> Bool {
        do throws(ApplicationError) {
            return try withTask { task throws(ApplicationError) in
                try ApplicationError.catching(SecTaskValidateForRequirement(task: task, requirement: requirement)) { (error: any Error) in
                    if case ConstraintError.taskIsNoLongerValid = error { .system(.noSuchProcess) } else { ApplicationError(security: error) }
                }
            }
        } catch .system(.noSuchProcess) { return false }
    }

    // --- [CODE]

    public func runningCode() async throws(ApplicationError) -> RunningCode {
        try await withCode { code, token throws(ApplicationError) in
            let (running, task) = try (unsafe unsafeBitCast(code, to: SecStaticCode.self), Self.task(token))
            let information: CFDictionary = try copy { unsafe SecCodeCopySigningInformation(running, SecCSFlags(rawValue: kSecCSDynamicInformation), $0) }
            let location: CFURL = try copy { unsafe SecCodeCopyPath(running, [], $0) }
            let identifier = try obtain { unsafe SecTaskCopySigningIdentifier(task, $0) }
            let status = try (information as? [String: Any])?[kSecCodeInfoStatus as String].map { value throws(ApplicationError) in try ApplicationError.require(value as? UInt32, or: .invalidData) }
            return RunningCode(identifier: identifier as String?, status: status.map(SecCodeStatus.init(rawValue:)), location: location as URL)
        }
    }

    public func codeSignature() async throws(ApplicationError) -> CodeSignature? { try await withCode { code, _ throws(ApplicationError) in try CodeSignature(reading: Self.onDisk(code)) } }

    @discardableResult public func validateCode(flags: SecCSFlags = .strictValidate) async throws(ApplicationError) -> CodeSignature {
        try await withCode { code, _ throws(ApplicationError) in
            let validity = reported { unsafe SecCodeCheckValidityWithErrors(code, flags, nil, $0) }
            return try CodeSignature(validated: Self.onDisk(code), validity, flags: flags)
        }
    }

    public func runsInstalledCode() async throws(ApplicationError) -> Bool {
        try await withCode { code, _ throws(ApplicationError) in
            switch reported({ unsafe SecCodeCheckValidityWithErrors(code, .strictValidate, nil, $0) }) {
            case (errSecSuccess, _): true
            case (errSecCSStaticCodeChanged, _): false
            case (let status, let error): throw ApplicationError(security: status, error: error)
            }
        }
    }

    public func satisfies(_ requirement: OnDiskCodeRequirement, flags: SecCSFlags = .strictValidate) async throws(ApplicationError) -> Bool {
        try await matching { code in SecCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement) }
    }

    public func satisfies(_ requirement: ProcessCodeRequirement, flags: SecCSFlags) async throws(ApplicationError) -> Bool {
        try await matching { code in SecCodeCheckValidityWithProcessRequirement(code: code, flags: flags, requirement: requirement) }
    }

    private func matching(_ validate: @Sendable (SecCode) -> ValidationResult) async throws(ApplicationError) -> Bool {
        do throws(ApplicationError) {
            return try await withCode { code, _ throws(ApplicationError) in try validate(code).isMatched }
        } catch .system(.noSuchProcess) { return false }
    }

    private static func onDisk(_ code: SecCode) throws(ApplicationError) -> SecStaticCode { try copy { unsafe SecCodeCopyStaticCode(code, [], $0) } }

    private static func task(_ token: audit_token_t) throws(ApplicationError) -> SecTask { try ApplicationError.require(SecTaskCreateWithAuditToken(nil, token), or: .system(.noMemory)) }

    private func withTask<Value>(_ body: (SecTask) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        try withToken { token throws(ApplicationError) in try body(Self.task(token)) }
    }

    private func withCode<Value: Sendable>(_ body: @Sendable (SecCode, audit_token_t) throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
        try await blocking { () throws(ApplicationError) in
            try withToken { token throws(ApplicationError) in
                let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary
                return try body(copy { unsafe SecCodeCopyGuestWithAttributes(nil, attributes, [], $0) }, token)
            }
        }
    }

    private func withToken<Value>(_ body: (audit_token_t) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        try read(mapping: ApplicationError.system) { () throws(ApplicationError) in
            try body(ApplicationError.catching(auditToken()) { (error: ProcessError) in error[case: \.system].map(ApplicationError.system) ?? .process(error) })
        }
    }
}
