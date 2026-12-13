internal import CoreFoundation
internal import CryptoKit
internal import Darwin
package import Encoding
package import Foundation
package import LightweightCodeRequirements
package import Processes
package import Security
package import System

// --- [CONSTANTS] -----------------------------------------------------------------------

extension SecCSFlags {
    package static let checkAllArchitectures = Self(rawValue: kSecCSCheckAllArchitectures)
    package static let checkNestedCode = Self(rawValue: kSecCSCheckNestedCode)
    package static let strictValidate = Self(rawValue: kSecCSStrictValidate)
    package static let standardValidation: Self = [.strictValidate, .checkAllArchitectures, .checkNestedCode, .checkTrustedAnchors]
}

// --- [MODELS] --------------------------------------------------------------------------

package struct CodeSignature: Equatable, Sendable {
    // --- [TYPES]

    package struct Certificate: Equatable, Sendable {
        package let commonName: String?
        package let summary: String
        package let sha256: Data

        init(_ certificate: SecCertificate) {
            commonName = copied { unsafe SecCertificateCopyCommonName(certificate, $0) }.value as String?
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            sha256 = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }
    }

    package struct Entitlements: Equatable, Sendable {
        package let values: [String: JSONValue]

        package init(values: [String: JSONValue]) { self.values = values }

        package func bool(_ key: String) -> Bool? { values[key].map(Self.parts(of:))?.flag }

        package func string(_ key: String) -> String? { values[key].map(Self.parts(of:))?.text }

        package func strings(_ key: String) -> [String]? { values[key].map(Self.parts(of:))?.items?.compactMap { item in Self.parts(of: item).text } }

        private static func parts(of value: JSONValue) -> (flag: Bool?, text: String?, items: [JSONValue]?) {
            switch value {
            case .bool(let flag): (flag, nil, nil)
            case .string(let text): (nil, text, nil)
            case .array(let items): (nil, nil, items)
            case .null, .integer, .unsignedInteger, .number, .object: (nil, nil, nil)
            }
        }
    }

    package struct Running: Equatable, Sendable {
        package let identifier: String?
        package let flags: SecCodeSignatureFlags
        package let location: URL
    }

    // --- [STATE]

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

extension CodeSignature {
    // --- [STATIC_CODE]

    package static func of(_ executable: FilePath, validating flags: SecCSFlags? = nil) throws(TrustError) -> Self? {
        let code = try staticCode(at: executable)
        return try decode(code, subject: executable.string, validity: flags.map { (flags: SecCSFlags) in reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) } })
    }

    package static func validate(_ executable: FilePath, flags: SecCSFlags = .standardValidation) throws(TrustError) {
        let code = try staticCode(at: executable)
        try verify(reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) }, subject: executable.string)
    }

    package static func satisfies(_ executable: FilePath, requirement: OnDiskCodeRequirement, flags: SecCSFlags = .standardValidation) throws(TrustError) -> Bool {
        try evaluate(SecStaticCodeCheckValidityWithOnDiskRequirement(code: staticCode(at: executable), flags: flags, requirement: requirement), subject: executable.string)
    }

    private static func staticCode(at executable: FilePath) throws(TrustError) -> SecStaticCode {
        try copy(executable.string) { unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], $0) }
    }

    // --- [DYNAMIC_CODE]

    package static func running(of process: ProcessInstance) throws(TrustError) -> Running {
        try inspecting(process, { token, subject throws(TrustError) in try (guest(token, subject), task(token, subject)) }) { (running: (SecCode, SecTask)) throws(TrustError) in
            let subject = process.rawValue
            let (code, task) = running
            let identifier = try obtain(subject) { unsafe SecTaskCopySigningIdentifier(task, $0) }
            let staticCode = try copy(subject) { unsafe SecCodeCopyStaticCode(code, [], $0) }
            let information: CFDictionary = try copy(subject) { unsafe SecCodeCopySigningInformation(staticCode, [], $0) }
            let flags = (information as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 ?? 0
            let location: CFURL = try copy(subject) { unsafe SecCodeCopyPath(staticCode, [], $0) }
            return Running(identifier: identifier as String?, flags: SecCodeSignatureFlags(rawValue: flags), location: location as URL)
        }
    }

    package static func of(_ process: ProcessInstance, validating flags: SecCSFlags? = nil) throws(TrustError) -> Self? {
        try inspecting(process, guest) { code throws(TrustError) -> Self? in
            try decode(
                copy(process.rawValue) { unsafe SecCodeCopyStaticCode(code, [], $0) }, subject: process.rawValue,
                validity: flags.map { (flags: SecCSFlags) in reported { unsafe SecCodeCheckValidityWithErrors(code, flags, nil, $0) } })
        }
    }

    package static func identifier(of process: ProcessInstance) throws(TrustError) -> String? {
        try inspecting(process, task) { task throws(TrustError) -> String? in try obtain(process.rawValue) { unsafe SecTaskCopySigningIdentifier(task, $0) } as String? }
    }

    package static func runsInstalledCode(_ process: ProcessInstance) throws(TrustError) -> Bool {
        try inspecting(process, guest) { code throws(TrustError) -> Bool in
            switch reported({ unsafe SecCodeCheckValidityWithErrors(code, .strictValidate, nil, $0) }) {
            case (errSecSuccess, _): true
            case (errSecCSStaticCodeChanged, _): false
            case let (status, error): throw .init(subject: process.rawValue, status: status, error: error)
            }
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: OnDiskCodeRequirement, flags: SecCSFlags = .strictValidate) throws(TrustError) -> Bool {
        try inspecting(process, guest) { code throws(TrustError) in
            try evaluate(SecCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement), subject: process.rawValue)
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: ProcessCodeRequirement) throws(TrustError) -> Bool {
        try inspecting(process, task) { task throws(TrustError) in
            try TrustError.catching(
                subject: process.rawValue,
                as: { (error: any Error) -> TrustError.Reason in
                    switch error {
                    case ConstraintError.taskIsNoLongerValid: .system(.noSuchProcess)
                    case let failure: TrustError(subject: process.rawValue, failure).reason
                    }
                }
            ) { try SecTaskValidateForRequirement(task: task, requirement: requirement) }
        }
    }

    package static func entitlements(_ keys: [String], of process: ProcessInstance) throws(TrustError) -> Entitlements {
        try inspecting(process, task) { task throws(TrustError) -> Entitlements in
            try Entitlements(values: decodeEntitlements(obtain(process.rawValue) { unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, $0) }, subject: process.rawValue))
        }
    }

    package static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(TrustError) -> [ProcessInstance] {
        try TrustError.catching(subject: String(geteuid())) { try ProcessInstance.currentUser() }.filter { instance throws(TrustError) in
            switch Result(catching: { () throws(TrustError) in try satisfies(instance, requirement: requirement) }) {
            case .success(let matched): matched
            case .failure(let error) where error.reason == .system(.noSuchProcess): false
            case .failure(let error): throw error
            }
        }
    }

    private static func inspecting<Handle, Value>(
        _ process: ProcessInstance, _ handle: (audit_token_t, String) throws(TrustError) -> Handle, _ body: (Handle) throws(TrustError) -> Value
    ) throws(TrustError) -> Value {
        try process.read(exited: TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))) { () throws(TrustError) -> Value in
            let token = try TrustError.catching(subject: process.rawValue, as: { (error: ProcessError) in error.reason == .system(.noSuchProcess) ? .system(.noSuchProcess) : .process(error) }) {
                () throws(ProcessError) in try process.auditToken()
            }
            return try body(handle(token, process.rawValue))
        }
    }

    private static func guest(_ token: audit_token_t, _ subject: String) throws(TrustError) -> SecCode {
        try copy(subject) { unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary, [], $0) }
    }

    private static func task(_ token: audit_token_t, _ subject: String) throws(TrustError) -> SecTask {
        switch SecTaskCreateWithAuditToken(nil, token) {
        case let task?: task
        case nil: throw .init(subject: subject, reason: .system(.noMemory))
        }
    }

    // --- [DECODING]

    private static func decode(_ code: SecStaticCode, subject: String, validity: (result: OSStatus, error: CFError?)?) throws(TrustError) -> Self? {
        try validity.map { (report: (result: OSStatus, error: CFError?)) throws(TrustError) in try verify(report, subject: subject) }
        let information: CFDictionary = try copy(subject) { signing in
            unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation), signing)
        }
        let fields: [String: Any] =
            switch information as? [String: Any] {
            case let fields?: fields
            case nil: throw .init(subject: subject, reason: .invalidData)
            }
        let location: CFURL = try copy(subject) { unsafe SecCodeCopyPath(code, [], $0) }
        let requirement = copied { unsafe SecCodeCopyDesignatedRequirement(code, [], $0) }.value.flatMap { designated in copied { unsafe SecRequirementCopyString(designated, [], $0) }.value }
        let signed: (identifier: String?, flags: UInt32?, cdHashes: [Data]?, uniqueHash: Data?) = (
            fields[kSecCodeInfoIdentifier as String] as? String, fields[kSecCodeInfoFlags as String] as? UInt32, fields[kSecCodeInfoCdHashes as String] as? [Data],
            fields[kSecCodeInfoUnique as String] as? Data
        )
        return switch signed {
        case let (identifier?, flags?, cdHashes?, uniqueHash?):
            try Self(
                identifier: identifier, teamIdentifier: fields[kSecCodeInfoTeamIdentifier as String] as? String,
                bundleIdentifier: (fields[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String, location: location as URL,
                flags: SecCodeSignatureFlags(rawValue: flags), entitlements: Entitlements(values: decodeEntitlements(fields[kSecCodeInfoEntitlementsDict as String], subject: subject)),
                cdHashes: cdHashes, uniqueHash: uniqueHash, designatedRequirement: requirement as String?,
                certificates: (fields[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []).map(Certificate.init),
                notarizationTicket: fields[kSecCodeInfoStapledNotarizationTicket as String] as? Data)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): nil
        }
    }

    private static func verify(_ report: (result: OSStatus, error: CFError?), subject: String) throws(TrustError) {
        let refusal: TrustError? = report.result == errSecSuccess ? nil : .init(subject: subject, status: report.result, error: report.error)
        _ = try refusal.map { error throws(TrustError) in throw error }
    }

    static func decodeEntitlements(_ entitlements: Any?, subject: String) throws(TrustError) -> [String: JSONValue] {
        switch try entitlements.map({ value throws(TrustError) in try json(value, subject: subject) }) {
        case nil: [:]
        case .object(let values): values
        case .null, .bool, .integer, .unsignedInteger, .number, .string, .array: throw .init(subject: subject, reason: .invalidData)
        }
    }

    private static func json(_ value: Any, subject: String) throws(TrustError) -> JSONValue {
        switch value {
        case is NSNull: .null
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber where CFNumberIsFloatType(number): .number(number.doubleValue)
        case let number as NSNumber: number.compare(NSNumber(value: Int64.max)) == .orderedDescending ? .unsignedInteger(UInt128(number.uint64Value)) : .integer(Int128(number.int64Value))
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        case let data as Data: .string(data.base64EncodedString())
        case let items as [Any]: .array(try items.map { item throws(TrustError) in try json(item, subject: subject) })
        case let fields as [String: Any]: .object(try fields.mapValues { field throws(TrustError) in try json(field, subject: subject) })
        default: throw .init(subject: subject, reason: .invalidData)
        }
    }

    private static func evaluate(_ result: ValidationResult, subject: String) throws(TrustError) -> Bool {
        switch result.signatureIsValid ? result.requirementMatched : nil {
        case let matched?: matched
        case nil: throw .init(subject: subject, status: result.failureReason)
        }
    }
}
