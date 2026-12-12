internal import CoreFoundation
internal import CryptoKit
internal import Darwin
package import Encoding
package import Errors
package import Foundation
package import LightweightCodeRequirements
package import Processes
package import Security
package import System

// --- [CONSTANTS] -----------------------------------------------------------------------

extension SecCSFlags { package static let standardValidation: Self = [Self(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), .checkTrustedAnchors] }

// --- [MODELS] --------------------------------------------------------------------------

package struct CodeSignature: Equatable, Sendable {
    package struct Certificate: Equatable, Sendable {
        package let commonName: String?
        package let summary: String
        package let sha256: Data

        init(_ certificate: SecCertificate) {
            commonName = CodeSignature.copied { unsafe SecCertificateCopyCommonName(certificate, $0) }.value as String?
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            sha256 = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }
    }

    package struct Entitlements: Equatable, Sendable {
        package let values: [String: JSONValue]

        package func bool(_ key: String) -> Bool? {
            switch values[key] {
            case .bool(let flag): flag
            default: nil
            }
        }

        package func string(_ key: String) -> String? { values[key].flatMap(Self.text) }

        package func strings(_ key: String) -> [String]? {
            switch values[key] {
            case .array(let items): items.compactMap(Self.text)
            default: nil
            }
        }

        private static func text(_ value: JSONValue) -> String? {
            switch value {
            case .string(let text): text
            default: nil
            }
        }
    }

    package let identifier: String
    package let teamIdentifier: String?
    package let bundleIdentifier: String?
    package let location: URL
    package let flags: SecCodeSignatureFlags
    package let entitlements: Entitlements
    package let cdHashes: [Data]
    package let uniqueHash: Data
    package let designatedRequirement: String?
    package let certificates: [Certificate]
    package let notarizationTicket: Data?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeSignature {
    // --- [STATIC_CODE]

    package static func of(_ executable: FilePath, validating flags: SecCSFlags? = nil) throws(DomainError<TrustReason>) -> Self? {
        let code = try staticCode(at: executable)
        var error: Unmanaged<CFError>?
        return switch flags.map({ flags in unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, &error) }) ?? errSecSuccess {
        case errSecSuccess: try decode(code, subject: executable.string)
        case let status: throw .init(subject: executable.string, status: status, error: unsafe error?.takeRetainedValue())
        }
    }

    package static func satisfies(_ executable: FilePath, requirement: OnDiskCodeRequirement, flags: SecCSFlags = .standardValidation) throws(DomainError<TrustReason>) -> Bool {
        try evaluate(SecStaticCodeCheckValidityWithOnDiskRequirement(code: staticCode(at: executable), flags: flags, requirement: requirement), subject: executable.string)
    }

    private static func staticCode(at executable: FilePath) throws(DomainError<TrustReason>) -> SecStaticCode {
        try copy(executable.string) { unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], $0) }
    }

    // --- [DYNAMIC_CODE]

    package static func of(_ process: ProcessInstance) throws(DomainError<TrustReason>) -> Self? {
        try inspecting(process, guest) { code throws(DomainError<TrustReason>) in try decode(copy(process.rawValue) { unsafe SecCodeCopyStaticCode(code, [], $0) }, subject: process.rawValue) }
    }

    package static func runsInstalledCode(_ process: ProcessInstance) throws(DomainError<TrustReason>) -> Bool {
        try inspecting(process, guest) { code throws(DomainError<TrustReason>) -> Bool in
            var error: Unmanaged<CFError>?
            return switch unsafe SecCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil, &error) {
            case errSecSuccess: true
            case errSecCSStaticCodeChanged: false
            case let status: throw .init(subject: process.rawValue, status: status, error: unsafe error?.takeRetainedValue())
            }
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: OnDiskCodeRequirement) throws(DomainError<TrustReason>) -> Bool {
        try inspecting(process, guest) { code throws(DomainError<TrustReason>) in
            try evaluate(SecCodeCheckValidityWithOnDiskRequirement(code: code, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement), subject: process.rawValue)
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: ProcessCodeRequirement) throws(DomainError<TrustReason>) -> Bool {
        try inspecting(process, task) { task throws(DomainError<TrustReason>) in
            try DomainError<TrustReason>.catching(
                subject: process.rawValue, as: { (error: any Error) in (error as? ConstraintError) == .taskIsNoLongerValid ? .system(.noSuchProcess) : TrustReason(classifying: error) }
            ) { try SecTaskValidateForRequirement(task: task, requirement: requirement) }
        }
    }

    package static func entitlements(_ keys: [String], of process: ProcessInstance) throws(DomainError<TrustReason>) -> Entitlements {
        try inspecting(process, task) { task throws(DomainError<TrustReason>) -> Entitlements in
            var error: Unmanaged<CFError>?
            let values = unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, &error)
            return switch (values, unsafe error?.takeRetainedValue()) {
            case (nil, let failure?): throw DomainError<TrustReason>(subject: process.rawValue, failure)
            case (let values, _): try Entitlements(values: decodeEntitlements(values, subject: process.rawValue))
            }
        }
    }

    package static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(DomainError<TrustReason>) -> [ProcessInstance] {
        try DomainError<TrustReason>.catching(subject: String(geteuid())) { try ProcessInstance.currentUser() }.filter { instance throws(DomainError<TrustReason>) in
            switch Result(catching: { () throws(DomainError<TrustReason>) in try satisfies(instance, requirement: requirement) }) {
            case .success(let matched): matched
            case .failure(let error) where error.reason == .system(.noSuchProcess): false
            case .failure(let error): throw error
            }
        }
    }

    private static func inspecting<Handle, Value>(
        _ process: ProcessInstance, _ handle: (audit_token_t, String) throws(DomainError<TrustReason>) -> Handle, _ body: (Handle) throws(DomainError<TrustReason>) -> Value
    ) throws(DomainError<TrustReason>) -> Value {
        try process.read(exited: DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))) { () throws(DomainError<TrustReason>) -> Value in
            try body(
                handle(DomainError<TrustReason>.catching(subject: process.rawValue, as: TrustReason.process) { () throws(DomainError<ProcessReason>) in try process.auditToken() }, process.rawValue))
        }
    }

    private static func guest(_ token: audit_token_t, _ subject: String) throws(DomainError<TrustReason>) -> SecCode {
        try copy(subject) { unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary, [], $0) }
    }

    private static func task(_ token: audit_token_t, _ subject: String) throws(DomainError<TrustReason>) -> SecTask {
        switch SecTaskCreateWithAuditToken(nil, token) {
        case let task?: task
        case nil: throw .init(subject: subject, reason: .system(.noMemory))
        }
    }

    // --- [DECODING]

    private static func decode(_ code: SecStaticCode, subject: String) throws(DomainError<TrustReason>) -> Self? {
        let information: CFDictionary = try copy(subject) { signing in
            unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation), signing)
        }
        let fields = information as? [String: Any] ?? [:]
        func field<Value>(_ key: CFString) -> Value? { fields[key as String] as? Value }
        let location: CFURL = try copy(subject) { unsafe SecCodeCopyPath(code, [], $0) }
        let requirement = copied { unsafe SecCodeCopyDesignatedRequirement(code, [], $0) }.value.flatMap { designated in copied { unsafe SecRequirementCopyString(designated, [], $0) }.value }
        return switch (field(kSecCodeInfoIdentifier) as String?, field(kSecCodeInfoFlags) as UInt32?, field(kSecCodeInfoCdHashes) as [Data]?, field(kSecCodeInfoUnique) as Data?) {
        case let (identifier?, flags?, cdHashes?, uniqueHash?):
            try Self(
                identifier: identifier, teamIdentifier: field(kSecCodeInfoTeamIdentifier), bundleIdentifier: (field(kSecCodeInfoPList) as [String: Any]?)?[kCFBundleIdentifierKey as String] as? String,
                location: location as URL, flags: SecCodeSignatureFlags(rawValue: flags),
                entitlements: Entitlements(values: decodeEntitlements(fields[kSecCodeInfoEntitlementsDict as String], subject: subject)), cdHashes: cdHashes, uniqueHash: uniqueHash,
                designatedRequirement: requirement as String?, certificates: (field(kSecCodeInfoCertificates) as [SecCertificate]? ?? []).map(Certificate.init),
                notarizationTicket: field(kSecCodeInfoStapledNotarizationTicket))
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): nil
        }
    }

    static func decodeEntitlements(_ entitlements: Any?, subject: String) throws(DomainError<TrustReason>) -> [String: JSONValue] {
        switch try entitlements.map({ value throws(DomainError<TrustReason>) in try json(value, subject: subject) }) {
        case nil: [:]
        case .object(let values): values
        case .some: throw .init(subject: subject, reason: .invalidData)
        }
    }

    private static func json(_ value: Any, subject: String) throws(DomainError<TrustReason>) -> JSONValue {
        switch value {
        case is NSNull: .null
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber where CFNumberIsFloatType(number): .number(number.doubleValue)
        case let number as NSNumber: .integer(number.int64Value)
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        case let data as Data: .string(data.base64EncodedString())
        case let items as [Any]: .array(try items.map { item throws(DomainError<TrustReason>) in try json(item, subject: subject) })
        case let fields as [String: Any]: .object(try fields.mapValues { field throws(DomainError<TrustReason>) in try json(field, subject: subject) })
        default: throw .init(subject: subject, reason: .invalidData)
        }
    }

    private static func evaluate(_ result: ValidationResult, subject: String) throws(DomainError<TrustReason>) -> Bool {
        switch (result.signatureIsValid, result.requirementMatched) {
        case (true, let matched): matched
        case (false, _): throw .init(subject: subject, status: result.failureReason)
        }
    }

    @safe private static func copied<Value>(_ call: (UnsafeMutablePointer<Value?>) -> OSStatus) -> (status: OSStatus, value: Value?) {
        var value: Value?
        let status = unsafe call(&value)
        return (status, value)
    }

    @safe private static func copy<Value>(_ subject: String, _ call: (UnsafeMutablePointer<Value?>) -> OSStatus) throws(DomainError<TrustReason>) -> Value {
        switch copied(call) {
        case (errSecSuccess, let value?): value
        case (let status, _): throw .init(subject: subject, status: status)
        }
    }
}
