import CryptoKit
import Darwin
package import Encoding
internal import Errors
package import Foundation
package import LightweightCodeRequirements
package import Processes
package import Security
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct CodeSignature: Sendable {
    package struct Running: Sendable {
        package let identifier: String?
        package let status: SecCodeStatus
        package let location: URL
    }

    package struct Certificate: Equatable, Sendable {
        package let commonName: String?
        package let summary: String
        package let sha256: Data

        init(_ certificate: SecCertificate) {
            var common: CFString?
            let copied: OSStatus = unsafe SecCertificateCopyCommonName(certificate, &common)
            commonName = copied == errSecSuccess ? common as String? : nil
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            let der = SecCertificateCopyData(certificate) as Data
            sha256 = Data(SHA256.hash(data: der))
        }
    }

    package struct Entitlements: Equatable, Sendable {
        package let values: [String: JSONValue]

        package init(values: [String: JSONValue]) {
            self.values = values
        }

        package subscript(_ key: String) -> JSONValue? { values[key] }

        package func bool(_ key: String) -> Bool {
            switch values[key] {
                case .bool(let flag): flag
                default: false
            }
        }

        package func string(_ key: String) -> String? {
            switch values[key] {
                case .string(let value): value
                default: nil
            }
        }

        package func strings(_ key: String) -> [String]? {
            guard case .array(let items)? = values[key] else { return nil }
            return items.compactMap { item in
                switch item {
                    case .string(let value): value
                    default: nil
                }
            }
        }
    }

    package struct Notarization: Equatable, Sendable {
        package let ticket: Data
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
    package let notarization: Notarization?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeSignature {
    // --- [STATIC_CODE]

    package init?(at executable: FilePath) throws(TrustError) {
        let code: SecStaticCode = try Self.staticCode(at: executable)
        var copied: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation)
        let status: OSStatus = unsafe SecCodeCopySigningInformation(code, flags, &copied)
        guard status == errSecSuccess, let information = copied as? [String: Any] else { throw TrustError(subject: executable.string, status: status) }
        guard let identifier = information[kSecCodeInfoIdentifier as String] as? String,
            let rawFlags = information[kSecCodeInfoFlags as String] as? UInt32,
            let cdHashes = information[kSecCodeInfoCdHashes as String] as? [Data],
            let unique = information[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        var location: CFURL?
        let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
        guard located == errSecSuccess, let location else { throw TrustError(subject: executable.string, status: located) }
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
        try self.init(
            identifier: identifier,
            teamIdentifier: information[kSecCodeInfoTeamIdentifier as String] as? String,
            bundleIdentifier: (information[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String,
            location: location as URL,
            flags: SecCodeSignatureFlags(rawValue: rawFlags),
            entitlements: Entitlements(values: Self.decodeEntitlements(information[kSecCodeInfoEntitlementsDict as String], subject: executable.string)),
            cdHashes: cdHashes,
            uniqueHash: unique,
            designatedRequirement: requirementText,
            certificates: certificates,
            notarization: ticket.map(Notarization.init(ticket:)),
        )
    }

    package static func verify(at executable: FilePath, strict: Bool = true, nested: Bool = true) throws(TrustError) {
        let code: SecStaticCode = try staticCode(at: executable)
        let flags = SecCSFlags(rawValue: (strict ? kSecCSStrictValidate : 0) | (nested ? kSecCSCheckNestedCode : 0))
        var error: Unmanaged<CFError>?
        let status: OSStatus = unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, &error)
        let failure: CFError? = unsafe error?.takeRetainedValue()
        guard status == errSecSuccess else { throw TrustError(subject: executable.string, status: status, error: failure) }
    }

    package static func satisfies(at executable: FilePath, requirement: OnDiskCodeRequirement) throws(TrustError) -> Bool {
        let code: SecStaticCode = try staticCode(at: executable)
        let result: ValidationResult = SecStaticCodeCheckValidityWithOnDiskRequirement(
            code: code,
            flags: SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode),
            requirement: requirement,
        )
        return try evaluate(result, subject: executable.string)
    }

    private static func staticCode(at executable: FilePath) throws(TrustError) -> SecStaticCode {
        var code: SecStaticCode?
        let created: OSStatus = unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], &code)
        guard created == errSecSuccess, let code else { throw TrustError(subject: executable.string, status: created) }
        return code
    }

    private static func evaluate(_ result: ValidationResult, subject: String) throws(TrustError) -> Bool {
        guard result.signatureIsValid else { throw TrustError(subject: subject, status: result.failureReason) }
        return result.requirementMatched
    }

    private static func decodeEntitlements(_ entitlements: Any?, subject: String) throws(TrustError) -> [String: JSONValue] {
        guard let entitlements else { return [:] }
        do {
            return try PropertyListDecoder().decode([String: JSONValue].self, from: PropertyListSerialization.data(fromPropertyList: entitlements, format: .binary, options: 0))
        } catch {
            throw TrustError(subject: subject, error)
        }
    }

    // --- [DYNAMIC_CODE]

    package static func running(of process: ProcessInstance) throws(TrustError) -> Running {
        let task: SecTask = try securityTask(of: process)
        var error: Unmanaged<CFError>?
        let identifier: String? = unsafe SecTaskCopySigningIdentifier(task, &error) as String?
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if identifier == nil, let failure {
            throw process.hasExited
                ? TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))
                : TrustError(subject: process.rawValue, cfError: failure)
        }
        return try withCode(of: process) { (running: SecCode) throws(TrustError) -> Running in
            let code = unsafe unsafeDowncast(running, to: SecStaticCode.self)
            var copied: CFDictionary?
            let status: OSStatus = unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSDynamicInformation), &copied)
            guard status == errSecSuccess, let information = copied as? [String: Any] else { throw TrustError(subject: process.rawValue, status: status) }
            guard let dynamic = information[kSecCodeInfoStatus as String] as? UInt32 else { throw TrustError(subject: "status of \(process.rawValue)", reason: .absent) }
            var location: CFURL?
            let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
            guard located == errSecSuccess, let location else { throw TrustError(subject: process.rawValue, status: located) }
            return Running(identifier: identifier, status: SecCodeStatus(rawValue: dynamic), location: location as URL)
        }
    }

    package static func runsInstalledCode(_ process: ProcessInstance) throws(TrustError) -> Bool {
        try withCode(of: process) { (running: SecCode) throws(TrustError) -> Bool in
            var error: Unmanaged<CFError>?
            let status: OSStatus = unsafe SecCodeCheckValidityWithErrors(running, SecCSFlags(rawValue: kSecCSStrictValidate), nil, &error)
            let failure: CFError? = unsafe error?.takeRetainedValue()
            return switch status {
                case errSecSuccess: true
                case errSecCSStaticCodeChanged: false
                default: throw TrustError(subject: process.rawValue, status: status, error: failure)
            }
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: ProcessCodeRequirement) throws(TrustError) -> Bool {
        let task: SecTask = try securityTask(of: process)
        do {
            return try SecTaskValidateForRequirement(task: task, requirement: requirement)
        } catch ConstraintError.taskIsNoLongerValid {
            throw TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))
        } catch {
            throw TrustError(subject: process.rawValue, error)
        }
    }

    package static func satisfies(_ process: ProcessInstance, requirement: OnDiskCodeRequirement) throws(TrustError) -> Bool {
        try withCode(of: process) { (running: SecCode) throws(TrustError) -> Bool in
            let result: ValidationResult = SecCodeCheckValidityWithOnDiskRequirement(code: running, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement)
            return try evaluate(result, subject: process.rawValue)
        }
    }

    package static func entitlements(_ keys: [String], of process: ProcessInstance) throws(TrustError) -> Entitlements {
        let task: SecTask = try securityTask(of: process)
        var error: Unmanaged<CFError>?
        let values: CFDictionary? = unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, &error)
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if values == nil, let failure {
            throw process.hasExited
                ? TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))
                : TrustError(subject: process.rawValue, cfError: failure)
        }
        return try Entitlements(values: decodeEntitlements(values, subject: process.rawValue))
    }

    package static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(TrustError) -> [ProcessInstance] {
        let candidates = try Result { () throws(Errno) in try ProcessInstance.currentUser() }
            .mapError { error in TrustError(subject: String(geteuid()), reason: .system(error)) }
            .get()
        return
            try candidates
            .map { (instance: ProcessInstance) throws(TrustError) -> ProcessInstance? in
                do throws(TrustError) {
                    return try satisfies(instance, requirement: requirement) ? instance : nil
                } catch  where error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }

    private static func withCode<Value>(of process: ProcessInstance, _ body: (SecCode) throws(TrustError) -> Value) throws(TrustError) -> Value {
        guard !process.hasExited else { throw TrustError(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        var code: SecCode?
        let found: OSStatus
        if process.pid == getpid() {
            found = unsafe SecCodeCopySelf([], &code)
        } else {
            let token: audit_token_t = try auditToken(of: process)
            let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { bytes in unsafe Data(bytes) }] as CFDictionary
            found = unsafe SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        }
        guard found == errSecSuccess, let code else {
            if process.hasExited { throw TrustError(subject: process.rawValue, reason: .system(.noSuchProcess)) }
            throw TrustError(subject: process.rawValue, status: found)
        }
        do throws(TrustError) {
            return try body(code)
        } catch  where process.hasExited {
            throw TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))
        }
    }

    private static func auditToken(of process: ProcessInstance) throws(TrustError) -> audit_token_t {
        do throws(ProcessError) {
            return try process.auditToken()
        } catch  where error.reason == .system(.noSuchProcess) {
            throw TrustError(subject: process.rawValue, reason: .system(.noSuchProcess))
        } catch {
            throw TrustError(subject: process.rawValue, reason: .process(error))
        }
    }

    private static func securityTask(of process: ProcessInstance) throws(TrustError) -> SecTask {
        let token = try auditToken(of: process)
        guard let task = SecTaskCreateWithAuditToken(nil, token) else { throw TrustError(subject: process.rawValue, reason: .system(.noMemory)) }
        return task
    }
}
