internal import CasePathsCore
internal import Darwin
public import Encoding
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
    private func withGuestToken<Value>(_ body: (audit_token_t?) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        try read(mapping: ApplicationError.system) { () throws(ApplicationError) in
            let guest = pid == getpid() ? nil : try ApplicationError.catching(auditToken()) { (error: ProcessError) in error[case: \.system].map(ApplicationError.system) ?? .process(error) }
            return try body(guest)
        }
    }

    // --- [KERNEL]

    public func signingIdentifier() throws(ApplicationError) -> String? { try withTask(Self.identifier) }

    public func entitlement(_ key: String) throws(ApplicationError) -> JSONValue? {
        try withTask { task throws(ApplicationError) in try obtain { unsafe SecTaskCopyValueForEntitlement(task, key as CFString, $0) }.map(CodeSignature.Entitlements.value) }
    }

    public func entitlements(_ keys: [String]) throws(ApplicationError) -> CodeSignature.Entitlements {
        try withTask { task throws(ApplicationError) in
            try CodeSignature.Entitlements(ApplicationError.require(obtain { unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, $0) }, or: .absent))
        }
    }

    public func satisfies(_ requirement: ProcessCodeRequirement) throws(ApplicationError) -> Bool {
        do throws(ApplicationError) {
            return try withTask { task throws(ApplicationError) in
                try ApplicationError.catching(SecTaskValidateForRequirement(task: task, requirement: requirement), as: ApplicationError.init(security:))
            }
        } catch .system(.noSuchProcess), .constraint(.taskIsNoLongerValid) { return false }
    }

    private static func identifier(_ task: SecTask) throws(ApplicationError) -> String? { try obtain { unsafe SecTaskCopySigningIdentifier(task, $0) } as String? }

    private static func task(for guest: audit_token_t?) throws(ApplicationError) -> SecTask {
        let task =
            switch guest {
            case let token?: SecTaskCreateWithAuditToken(nil, token)
            case nil: SecTaskCreateFromSelf(nil)
            }
        return try ApplicationError.require(task, or: .system(.noMemory))
    }

    private func withTask<Value>(_ body: (SecTask) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
        try withGuestToken { guest throws(ApplicationError) in try body(Self.task(for: guest)) }
    }

    // --- [CODE]

    public func runningCode() async throws(ApplicationError) -> RunningCode {
        try await withCode { code, guest throws(ApplicationError) in
            let running = unsafe unsafeBitCast(code, to: SecStaticCode.self)
            let fields = try running.signingInformation(SecCSFlags(rawValue: kSecCSDynamicInformation))
            let status: UInt32? = try fields.securityAttribute(kSecCodeInfoStatus)
            return try RunningCode(identifier: Self.identifier(Self.task(for: guest)), status: status.map(SecCodeStatus.init(rawValue:)), location: running.location)
        }
    }

    public func codeSignature(flags: SecCSFlags = []) async throws(ApplicationError) -> CodeSignature? {
        try await withCode { code, _ throws(ApplicationError) in try CodeSignature(reading: Self.onDisk(code), flags: flags) }
    }

    @discardableResult public func validateCode(flags: SecCSFlags = .strictValidate) async throws(ApplicationError) -> CodeSignature {
        try await withCode { code, _ throws(ApplicationError) in try CodeSignature(validated: Self.onDisk(code), reported { unsafe SecCodeCheckValidityWithErrors(code, flags, nil, $0) }, flags: flags)
        }
    }

    public func runsInstalledCode() async throws(ApplicationError) -> Bool {
        try await withCode { code, _ throws(ApplicationError) in
            try codeValidity(reported { unsafe SecCodeCheckValidityWithErrors(code, .strictValidate, nil, $0) }, mismatch: errSecCSStaticCodeChanged)
        }
    }

    public func satisfies(_ requirement: OnDiskCodeRequirement, flags: SecCSFlags = .strictValidate) async throws(ApplicationError) -> Bool {
        try await matching { code in SecCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement) }
    }

    public func satisfies(_ requirement: ProcessCodeRequirement, flags: SecCSFlags) async throws(ApplicationError) -> Bool {
        try await matching { code in SecCodeCheckValidityWithProcessRequirement(code: code, flags: flags, requirement: requirement) }
    }

    private func matching(_ validate: @Sendable (SecCode) -> ValidationResult) async throws(ApplicationError) -> Bool {
        do throws(ApplicationError) { return try await withCode { code, _ throws(ApplicationError) in try validate(code).isMatched } } catch .system(.noSuchProcess) { return false }
    }

    private static func onDisk(_ code: SecCode) throws(ApplicationError) -> SecStaticCode { try copy { unsafe SecCodeCopyStaticCode(code, [], $0) } }

    private func withCode<Value: Sendable>(_ body: @Sendable (SecCode, audit_token_t?) throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
        try await blocking { () throws(ApplicationError) in
            try withGuestToken { guest throws(ApplicationError) in
                let code: SecCode = try copy { result in
                    switch guest {
                    case nil: return unsafe SecCodeCopySelf([], result)
                    case let token?:
                        let data = withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }
                        return unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], result)
                    }
                }
                return try body(code, guest)
            }
        }
    }
}
