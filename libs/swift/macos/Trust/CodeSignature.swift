internal import CoreFoundation
internal import CryptoKit
internal import Darwin
public import Encoding
package import Errors
public import Foundation
package import LightweightCodeRequirements
package import Processes
public import Security
package import System

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeSignature: Sendable {
    public struct VerificationOptions: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) {
            self.rawValue = rawValue
        }

        public static let strict = Self(rawValue: kSecCSStrictValidate)
        public static let allArchitectures = Self(rawValue: kSecCSCheckAllArchitectures)
        public static let nestedCode = Self(rawValue: kSecCSCheckNestedCode)
        public static let trustedAnchors = Self(rawValue: SecCSFlags.checkTrustedAnchors.rawValue)

        public static let standard: Self = [.strict, .allArchitectures, .nestedCode, .trustedAnchors]

        var secCSFlags: SecCSFlags { SecCSFlags(rawValue: rawValue) }
    }

    public struct Running: Equatable, Sendable {
        public let identifier: String?
        public let flags: SecCodeSignatureFlags
        public let location: URL

        public init(identifier: String?, flags: SecCodeSignatureFlags, location: URL) {
            (self.identifier, self.flags, self.location) = (identifier, flags, location)
        }
    }

    public struct Certificate: Equatable, Sendable {
        public let commonName: String?
        public let summary: String
        public let sha256: Data

        init(_ certificate: SecCertificate) {
            var common: CFString?
            let copied: OSStatus = unsafe SecCertificateCopyCommonName(certificate, &common)
            commonName = copied == errSecSuccess ? common as String? : nil
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            let der = SecCertificateCopyData(certificate) as Data
            sha256 = Data(SHA256.hash(data: der))
        }
    }

    public struct Entitlements: Equatable, Sendable {
        public let values: [String: JSONValue]

        public init(values: [String: JSONValue]) {
            self.values = values
        }

        public subscript(_ key: String) -> JSONValue? { values[key] }

        public func bool(_ key: String) -> Bool? {
            switch values[key] {
                case .bool(let flag): flag
                default: nil
            }
        }

        public func string(_ key: String) -> String? {
            switch values[key] {
                case .string(let value): value
                default: nil
            }
        }

        public func strings(_ key: String) -> [String]? {
            guard case .array(let items)? = values[key] else { return nil }
            return items.compactMap { item in
                switch item {
                    case .string(let value): value
                    default: nil
                }
            }
        }
    }

    public struct Notarization: Equatable, Sendable {
        public let ticket: Data

        public init(ticket: Data) {
            self.ticket = ticket
        }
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
    public let notarization: Notarization?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeSignature {
    // --- [STATIC_CODE]

    package init?(at executable: FilePath) throws(DomainError<TrustReason>) {
        let code: SecStaticCode = try Self.staticCode(at: executable)
        var copied: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation)
        let status: OSStatus = unsafe SecCodeCopySigningInformation(code, flags, &copied)
        guard status == errSecSuccess, let information = copied as? [String: Any] else { throw DomainError<TrustReason>(subject: executable.string, status: status) }
        guard let identifier = information[kSecCodeInfoIdentifier as String] as? String,
            let rawFlags = information[kSecCodeInfoFlags as String] as? UInt32,
            let cdHashes = information[kSecCodeInfoCdHashes as String] as? [Data],
            let unique = information[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        var location: CFURL?
        let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
        guard located == errSecSuccess, let location else { throw DomainError<TrustReason>(subject: executable.string, status: located) }
        var requirement: SecRequirement?
        var text: CFString?
        let requirementText: String? =
            if unsafe SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess,
                let requirement,
                unsafe SecRequirementCopyString(requirement, [], &text) == errSecSuccess
            {
                text as String?
            } else {
                nil
            }
        let certificates: [Certificate] = (information[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []).map(Certificate.init)
        let ticket = information[kSecCodeInfoStapledNotarizationTicket as String] as? Data
        self.init(
            identifier: identifier,
            teamIdentifier: information[kSecCodeInfoTeamIdentifier as String] as? String,
            bundleIdentifier: (information[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String,
            location: location as URL,
            flags: SecCodeSignatureFlags(rawValue: rawFlags),
            entitlements: Entitlements(values: try Self.decodeEntitlements(information[kSecCodeInfoEntitlementsDict as String], subject: executable.string)),
            cdHashes: cdHashes,
            uniqueHash: unique,
            designatedRequirement: requirementText,
            certificates: certificates,
            notarization: ticket.map(Notarization.init(ticket:)),
        )
    }

    package static func verify(at executable: FilePath, options: VerificationOptions = .standard) throws(DomainError<TrustReason>) {
        let code: SecStaticCode = try staticCode(at: executable)
        var error: Unmanaged<CFError>?
        let status: OSStatus = unsafe SecStaticCodeCheckValidityWithErrors(code, options.secCSFlags, nil, &error)
        let failure: CFError? = unsafe error?.takeRetainedValue()
        guard status == errSecSuccess else { throw DomainError<TrustReason>(subject: executable.string, status: status, error: failure) }
    }

    package static func satisfies(
        at executable: FilePath,
        requirement: OnDiskCodeRequirement,
        options: VerificationOptions = .standard,
    ) throws(DomainError<TrustReason>) -> Bool {
        let code: SecStaticCode = try staticCode(at: executable)
        let result: ValidationResult = SecStaticCodeCheckValidityWithOnDiskRequirement(
            code: code,
            flags: options.secCSFlags,
            requirement: requirement,
        )
        return try evaluate(result, subject: executable.string)
    }

    private static func staticCode(at executable: FilePath) throws(DomainError<TrustReason>) -> SecStaticCode {
        var code: SecStaticCode?
        let created: OSStatus = unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], &code)
        guard created == errSecSuccess, let code else { throw DomainError<TrustReason>(subject: executable.string, status: created) }
        return code
    }

    private static func evaluate(_ result: ValidationResult, subject: String) throws(DomainError<TrustReason>) -> Bool {
        guard result.signatureIsValid else { throw DomainError<TrustReason>(subject: subject, status: result.failureReason) }
        return result.requirementMatched
    }

    static func decodeEntitlements(_ entitlements: Any?, subject: String) throws(DomainError<TrustReason>) -> [String: JSONValue] {
        guard let entitlements else { return [:] }
        guard let dictionary = entitlements as? [String: Any] else {
            throw DomainError<TrustReason>(subject: subject, reason: .invalidData)
        }
        let pairs: [(String, JSONValue)] = try dictionary.map { key, value throws(DomainError<TrustReason>) in
            (key, try decodePropertyListValue(value, subject: subject))
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    private static func decodePropertyListValue(_ value: Any, subject: String) throws(DomainError<TrustReason>) -> JSONValue {
        switch value {
            case is NSNull:
                return .null
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return .bool(number.boolValue)
                }
                if CFNumberIsFloatType(number) {
                    return .number(number.doubleValue)
                }
                return .integer(number.int64Value)
            case let text as String:
                return .string(text)
            case let date as Date:
                return .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            case let data as Data:
                return .string(data.base64EncodedString())
            case let items as [Any]:
                return .array(try items.map { item throws(DomainError<TrustReason>) in try decodePropertyListValue(item, subject: subject) })
            case let dictionary as [String: Any]:
                return .object(try decodeEntitlements(dictionary, subject: subject))
            default:
                throw DomainError<TrustReason>(subject: subject, reason: .invalidData)
        }
    }

    // --- [DYNAMIC_CODE]

    package static func running(of process: ProcessInstance) throws(DomainError<TrustReason>) -> Running {
        let task: SecTask = try securityTask(of: process)
        var error: Unmanaged<CFError>?
        let identifier: String? = unsafe SecTaskCopySigningIdentifier(task, &error) as String?
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if identifier == nil, let failure {
            throw process.hasExited
                ? DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
                : DomainError<TrustReason>(subject: process.rawValue, cfError: failure)
        }
        return try withCode(of: process) { (running: SecCode) throws(DomainError<TrustReason>) -> Running in
            var copiedStatic: SecStaticCode?
            let staticStatus: OSStatus = unsafe SecCodeCopyStaticCode(running, [], &copiedStatic)
            guard staticStatus == errSecSuccess, let code = copiedStatic else {
                throw DomainError<TrustReason>(subject: process.rawValue, status: staticStatus)
            }
            var copied: CFDictionary?
            let status: OSStatus = unsafe SecCodeCopySigningInformation(code, [], &copied)
            guard status == errSecSuccess, let information = copied as? [String: Any] else {
                throw DomainError<TrustReason>(subject: process.rawValue, status: status)
            }
            let rawFlags = information[kSecCodeInfoFlags as String] as? UInt32 ?? 0
            var location: CFURL?
            let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
            guard located == errSecSuccess, let location else { throw DomainError<TrustReason>(subject: process.rawValue, status: located) }
            return Running(identifier: identifier, flags: SecCodeSignatureFlags(rawValue: rawFlags), location: location as URL)
        }
    }

    package static func runsInstalledCode(_ process: ProcessInstance) throws(DomainError<TrustReason>) -> Bool {
        try withCode(of: process) { (running: SecCode) throws(DomainError<TrustReason>) -> Bool in
            var error: Unmanaged<CFError>?
            let status: OSStatus = unsafe SecCodeCheckValidityWithErrors(running, SecCSFlags(rawValue: kSecCSStrictValidate), nil, &error)
            let failure: CFError? = unsafe error?.takeRetainedValue()
            return switch status {
                case errSecSuccess: true
                case errSecCSStaticCodeChanged: false
                default: throw DomainError<TrustReason>(subject: process.rawValue, status: status, error: failure)
            }
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: ProcessCodeRequirement) throws(DomainError<TrustReason>) -> Bool {
        let task: SecTask = try securityTask(of: process)
        do {
            return try SecTaskValidateForRequirement(task: task, requirement: requirement)
        } catch ConstraintError.taskIsNoLongerValid {
            throw DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
        } catch {
            throw DomainError<TrustReason>(subject: process.rawValue, error)
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: OnDiskCodeRequirement) throws(DomainError<TrustReason>) -> Bool {
        try withCode(of: process) { (running: SecCode) throws(DomainError<TrustReason>) -> Bool in
            let result: ValidationResult = SecCodeCheckValidityWithOnDiskRequirement(code: running, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement)
            return try evaluate(result, subject: process.rawValue)
        }
    }

    package static func entitlements(_ keys: [String], of process: ProcessInstance) throws(DomainError<TrustReason>) -> Entitlements {
        let task: SecTask = try securityTask(of: process)
        var error: Unmanaged<CFError>?
        let values: CFDictionary? = unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, &error)
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if values == nil, let failure {
            throw process.hasExited
                ? DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
                : DomainError<TrustReason>(subject: process.rawValue, cfError: failure)
        }
        return try Entitlements(values: decodeEntitlements(values, subject: process.rawValue))
    }

    package static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(DomainError<TrustReason>) -> [ProcessInstance] {
        try currentUserProcesses()
            .map { (instance: ProcessInstance) throws(DomainError<TrustReason>) -> ProcessInstance? in
                do throws(DomainError<TrustReason>) {
                    return try satisfies(instance, requirement: requirement) ? instance : nil
                } catch  where error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }

    private static func currentUserProcesses() throws(DomainError<TrustReason>) -> [ProcessInstance] {
        do throws(Errno) {
            return try ProcessInstance.currentUser()
        } catch {
            throw DomainError<TrustReason>(subject: String(geteuid()), reason: .system(error))
        }
    }

    private static func copyDynamicCode(of process: ProcessInstance) throws(DomainError<TrustReason>) -> (status: OSStatus, code: SecCode?) {
        var code: SecCode?
        let status: OSStatus =
            switch process.pid == getpid() {
                case true:
                    unsafe SecCodeCopySelf([], &code)
                case false:
                    try { () throws(DomainError<TrustReason>) -> OSStatus in
                        let token: audit_token_t = try auditToken(of: process)
                        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary
                        return unsafe SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
                    }()
            }
        return (status, code)
    }

    private static func withCode<Value>(of process: ProcessInstance, _ body: (SecCode) throws(DomainError<TrustReason>) -> Value) throws(DomainError<TrustReason>) -> Value {
        guard !process.hasExited else { throw DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        let (found, code) = try copyDynamicCode(of: process)
        guard found == errSecSuccess, let code else {
            throw process.hasExited
                ? DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
                : DomainError<TrustReason>(subject: process.rawValue, status: found)
        }
        do throws(DomainError<TrustReason>) {
            return try body(code)
        } catch  where process.hasExited {
            throw DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
        }
    }

    private static func auditToken(of process: ProcessInstance) throws(DomainError<TrustReason>) -> audit_token_t {
        do throws(DomainError<ProcessReason>) {
            return try process.auditToken()
        } catch  where error.reason == .system(.noSuchProcess) {
            throw DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noSuchProcess))
        } catch {
            throw DomainError<TrustReason>(subject: process.rawValue, reason: .process(error))
        }
    }

    private static func securityTask(of process: ProcessInstance) throws(DomainError<TrustReason>) -> SecTask {
        let token = try auditToken(of: process)
        guard let task = SecTaskCreateWithAuditToken(nil, token) else { throw DomainError<TrustReason>(subject: process.rawValue, reason: .system(.noMemory)) }
        return task
    }
}
