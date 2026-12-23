internal import CasePathsCore
internal import CoreFoundation
internal import CryptoKit
internal import Darwin
public import Encoding
public import Foundation
public import LightweightCodeRequirements
public import Processes
public import Security
public import System

// --- [VALUES] --------------------------------------------------------------------------

extension SecCSFlags {
    public static let checkAllArchitectures = Self(rawValue: kSecCSCheckAllArchitectures)
    public static let checkNestedCode = Self(rawValue: kSecCSCheckNestedCode)
    public static let strictValidate = Self(rawValue: kSecCSStrictValidate)
    public static let standardValidation: Self = [.strictValidate, .checkAllArchitectures, .checkNestedCode, .checkTrustedAnchors]
}

// --- [TYPES] ---------------------------------------------------------------------------

public struct CodeSignature: Equatable, Sendable {
    public struct Certificate: Equatable, Sendable {
        public let commonName: String?
        public let summary: String
        public let sha256: Data

        init(_ certificate: SecCertificate) {
            commonName = copied { unsafe SecCertificateCopyCommonName(certificate, $0) }.value as String?
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            sha256 = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }
    }

    public struct Entitlements: Equatable, Sendable {
        public let values: [String: JSONValue]

        public init(values: [String: JSONValue]) { self.values = values }

        public func bool(_ key: String) -> Bool? { values[key].map(Self.parts(of:))?.flag }

        public func string(_ key: String) -> String? { values[key].map(Self.parts(of:))?.text }

        public func strings(_ key: String) -> [String]? { values[key].map(Self.parts(of:))?.items?.compactMap { item in Self.parts(of: item).text } }

        private static func parts(of value: JSONValue) -> (flag: Bool?, text: String?, items: [JSONValue]?) {
            switch value {
            case .bool(let flag): (flag, nil, nil)
            case .string(let text): (nil, text, nil)
            case .array(let items): (nil, nil, items)
            case .null, .integer, .unsignedInteger, .number, .object: (nil, nil, nil)
            }
        }
    }

    public struct Running: Equatable, Sendable {
        public let identifier: String?
        public let flags: SecCodeSignatureFlags
        public let location: URL
    }

    public let identifier: String
    public let teamIdentifier: String?
    public let bundleIdentifier: String?
    public let location: URL
    public let flags: SecCodeSignatureFlags
    public let entitlements: Entitlements
    public let cdHashes: [Data]
    public let uniqueHash: Data
    public let designatedRequirement: String?
    public let certificates: [Certificate]
    public let notarizationTicket: Data?
}

extension CodeSignature {

    // --- [STATIC_CODE]

    public static func of(_ executable: FilePath, validating flags: SecCSFlags? = nil) throws(ApplicationError) -> Self? {
        let code = try staticCode(at: executable)
        return try decode(code, validity: flags.map { (flags: SecCSFlags) in reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) } })
    }

    public static func validate(_ executable: FilePath, flags: SecCSFlags = .standardValidation) throws(ApplicationError) {
        let code = try staticCode(at: executable)
        try verify(reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) })
    }

    public static func satisfies(_ executable: FilePath, requirement: OnDiskCodeRequirement, flags: SecCSFlags = .standardValidation) throws(ApplicationError) -> Bool {
        try evaluate(SecStaticCodeCheckValidityWithOnDiskRequirement(code: staticCode(at: executable), flags: flags, requirement: requirement))
    }

    private static func staticCode(at executable: FilePath) throws(ApplicationError) -> SecStaticCode {
        try copy { unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], $0) }
    }

    // --- [DYNAMIC_CODE]

    public static func running(of process: ProcessInstance) throws(ApplicationError) -> Running {
        try inspecting(
            process, { token throws(ApplicationError) in try (guest(token), task(token)) },
            { (running: (SecCode, SecTask)) throws(ApplicationError) in
                let (code, task) = running
                let identifier = try obtain { unsafe SecTaskCopySigningIdentifier(task, $0) }
                let staticCode = try copy { unsafe SecCodeCopyStaticCode(code, [], $0) }
                let information: CFDictionary = try copy { unsafe SecCodeCopySigningInformation(staticCode, [], $0) }
                let flags = (information as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 ?? 0
                let location: CFURL = try copy { unsafe SecCodeCopyPath(staticCode, [], $0) }
                return Running(identifier: identifier as String?, flags: SecCodeSignatureFlags(rawValue: flags), location: location as URL)
            })
    }

    public static func of(_ process: ProcessInstance, validating flags: SecCSFlags? = nil) throws(ApplicationError) -> Self? {
        try inspecting(process, guest) { code throws(ApplicationError) -> Self? in
            try decode(copy { unsafe SecCodeCopyStaticCode(code, [], $0) }, validity: flags.map { (flags: SecCSFlags) in reported { unsafe SecCodeCheckValidityWithErrors(code, flags, nil, $0) } })
        }
    }

    public static func identifier(of process: ProcessInstance) throws(ApplicationError) -> String? {
        try inspecting(process, task) { task throws(ApplicationError) -> String? in try obtain { unsafe SecTaskCopySigningIdentifier(task, $0) } as String? }
    }

    public static func runsInstalledCode(_ process: ProcessInstance) throws(ApplicationError) -> Bool {
        try inspecting(process, guest) { code throws(ApplicationError) -> Bool in
            switch reported({ unsafe SecCodeCheckValidityWithErrors(code, .strictValidate, nil, $0) }) {
            case (errSecSuccess, _): true
            case (errSecCSStaticCodeChanged, _): false
            case (let status, let error): throw .init(security: status, error: error)
            }
        }
    }

    public static func satisfies(_ process: ProcessInstance, requirement: OnDiskCodeRequirement, flags: SecCSFlags = .strictValidate) throws(ApplicationError) -> Bool {
        try inspecting(process, guest) { code throws(ApplicationError) in try evaluate(SecCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement)) }
    }

    public static func satisfies(_ process: ProcessInstance, requirement: ProcessCodeRequirement) throws(ApplicationError) -> Bool {
        try inspecting(process, task) { task throws(ApplicationError) in
            try ApplicationError.catching(
                as: { (error: any Error) -> ApplicationError.Reason in
                    switch error {
                    case ConstraintError.taskIsNoLongerValid: .system(.noSuchProcess)
                    case let failure: ApplicationError(security: failure).reason
                    }
                }, { try SecTaskValidateForRequirement(task: task, requirement: requirement) })
        }
    }

    public static func entitlements(_ keys: [String], of process: ProcessInstance) throws(ApplicationError) -> Entitlements {
        try inspecting(process, task) { task throws(ApplicationError) -> Entitlements in
            try Entitlements(values: decodeEntitlements(obtain { unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, $0) }))
        }
    }

    public static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(ApplicationError) -> [ProcessInstance] {
        try ApplicationError.catching { try ProcessInstance.currentUser() }.filter { instance throws(ApplicationError) in
            switch Result(catching: { () throws(ApplicationError) in try satisfies(instance, requirement: requirement) }) {
            case .success(let matched): matched
            case .failure(let error) where error.reason[case: \.system] == .noSuchProcess: false
            case .failure(let error): throw error
            }
        }
    }

    private static func inspecting<Handle, Value>(
        _ process: ProcessInstance, _ handle: (audit_token_t) throws(ApplicationError) -> Handle, _ body: (Handle) throws(ApplicationError) -> Value
    ) throws(ApplicationError) -> Value {
        try process.read(exited: ApplicationError(.system(.noSuchProcess))) { () throws(ApplicationError) -> Value in
            let token = try ApplicationError.catching(
                as: { (error: ProcessError) -> ApplicationError.Reason in
                    switch error.reason {
                    case .system(.noSuchProcess): .system(.noSuchProcess)
                    default: .process(error)
                    }
                }, { () throws(ProcessError) in try process.auditToken() })
            return try body(handle(token))
        }
    }

    private static func guest(_ token: audit_token_t) throws(ApplicationError) -> SecCode {
        try copy { unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary, [], $0) }
    }

    private static func task(_ token: audit_token_t) throws(ApplicationError) -> SecTask {
        switch SecTaskCreateWithAuditToken(nil, token) {
        case let task?: task
        case nil: throw .init(.system(.noMemory))
        }
    }

    // --- [DECODING]

    private static func decode(_ code: SecStaticCode, validity: (result: OSStatus, error: CFError?)?) throws(ApplicationError) -> Self? {
        try verify(validity)
        let information: CFDictionary = try copy { signing in
            unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation), signing)
        }
        let fields: [String: Any] =
            switch information as? [String: Any] {
            case let fields?: fields
            case nil: throw .init(.invalidData)
            }
        let location: CFURL = try copy { unsafe SecCodeCopyPath(code, [], $0) }
        let requirement = copied { unsafe SecCodeCopyDesignatedRequirement(code, [], $0) }.value.flatMap { designated in copied { unsafe SecRequirementCopyString(designated, [], $0) }.value }
        let signed: (identifier: String?, flags: UInt32?, cdHashes: [Data]?, uniqueHash: Data?) = (
            fields[kSecCodeInfoIdentifier as String] as? String, fields[kSecCodeInfoFlags as String] as? UInt32, fields[kSecCodeInfoCdHashes as String] as? [Data],
            fields[kSecCodeInfoUnique as String] as? Data
        )
        return switch signed {
        case (let identifier?, let flags?, let cdHashes?, let uniqueHash?):
            try Self(
                identifier: identifier, teamIdentifier: fields[kSecCodeInfoTeamIdentifier as String] as? String,
                bundleIdentifier: (fields[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String, location: location as URL,
                flags: SecCodeSignatureFlags(rawValue: flags), entitlements: Entitlements(values: decodeEntitlements(fields[kSecCodeInfoEntitlementsDict as String])), cdHashes: cdHashes,
                uniqueHash: uniqueHash, designatedRequirement: requirement as String?, certificates: (fields[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []).map(Certificate.init),
                notarizationTicket: fields[kSecCodeInfoStapledNotarizationTicket as String] as? Data)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): nil
        }
    }

    static func decodeEntitlements(_ entitlements: Any?) throws(ApplicationError) -> [String: JSONValue] {
        switch try entitlements.map({ value throws(ApplicationError) in try json(value) }) {
        case nil: [:]
        case .object(let values): values
        case .null, .bool, .integer, .unsignedInteger, .number, .string, .array: throw .init(.invalidData)
        }
    }

    private static func json(_ value: Any) throws(ApplicationError) -> JSONValue {
        switch value {
        case is NSNull: .null
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber where CFNumberIsFloatType(number): .number(number.doubleValue)
        case let number as NSNumber: number.compare(NSNumber(value: Int64.max)) == .orderedDescending ? .unsignedInteger(UInt128(number.uint64Value)) : .integer(Int128(number.int64Value))
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        case let data as Data: .string(data.base64EncodedString())
        case let items as [Any]: .array(try items.map { item throws(ApplicationError) in try json(item) })
        case let fields as [String: Any]: .object(try fields.mapValues { field throws(ApplicationError) in try json(field) })
        default: throw .init(.invalidData)
        }
    }

    // --- [VALIDATION]

    private static func verify(_ report: (result: OSStatus, error: CFError?)?) throws(ApplicationError) {
        switch report?.result {
        case nil, errSecSuccess: ()
        case let status?: throw .init(security: status, error: report?.error)
        }
    }

    private static func evaluate(_ result: ValidationResult) throws(ApplicationError) -> Bool {
        switch result.signatureIsValid ? result.requirementMatched : nil {
        case let matched?: matched
        case nil: throw .init(security: result.failureReason)
        }
    }
}
