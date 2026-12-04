import Darwin
package import Encoding
package import Foundation
package import LightweightCodeRequirements
package import Security
package import System

// --- [MODELS] --------------------------------------------------------------------------

extension ProcessInstance {
    // --- [CODE_SIGNATURE]

    package static func signingInformation(of executable: FilePath) throws(ProcessFailure) -> SigningInformation? {
        try SigningInformation(staticCode(at: executable), subject: executable.string)
    }

    package static func checkValidity(of executable: FilePath) throws(ProcessFailure) {
        let code: SecStaticCode = try staticCode(at: executable)
        var error: Unmanaged<CFError>?
        let status: OSStatus = unsafe SecStaticCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil, &error)
        guard status == errSecSuccess else { throw refusal(of: executable.string, status, unsafe error?.takeRetainedValue()) }
    }

    package static func code(at executable: FilePath, satisfies requirement: OnDiskCodeRequirement) throws(ProcessFailure) -> Bool {
        let code: SecStaticCode = try staticCode(at: executable)
        let result: ValidationResult = SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), requirement: requirement)
        return try evaluate(result, of: executable.string)
    }

    package static func userProcesses(satisfying requirement: ProcessCodeRequirement) throws(ProcessFailure) -> [Self] {
        let (effective, real): (uid_t, uid_t) = (geteuid(), getuid())
        let candidates: [Self]
        do throws(Errno) {
            candidates = try unsafe instances(PROC_UID_ONLY, of: effective) { (row: kinfo_proc) -> Bool in
                unsafe row.kp_eproc.e_ucred.cr_uid == effective && row.kp_eproc.e_pcred.p_ruid == real
            }
        } catch {
            throw ProcessFailure(subject: String(effective), reason: .system(error))
        }
        return try candidates.map { (instance: Self) throws(ProcessFailure) -> Self? in
            do throws(ProcessFailure) {
                return try instance.satisfies(requirement) ? instance : nil
            } catch  where error.reason == .system(.noSuchProcess) {
                return nil
            }
        }
        .compactMap(\.self)
    }

    package func runningCode() throws(ProcessFailure) -> RunningCode {
        let task: SecTask = try securityTask()
        var error: Unmanaged<CFError>?
        let identifier: String? = unsafe SecTaskCopySigningIdentifier(task, &error) as String?
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if identifier == nil, let failure { throw ProcessFailure(subject: rawValue, reason: .system(Errno(rawValue: Int32(CFErrorGetCode(failure))))) }
        return try withCode { (running: SecCode) throws(ProcessFailure) -> RunningCode in
            let code: SecStaticCode = unsafe unsafeBitCast(running, to: SecStaticCode.self)
            var copied: CFDictionary?
            let status: OSStatus = unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSDynamicInformation), &copied)
            guard let information = copied as? [String: Any] else { throw refusal(of: rawValue, status, nil) }
            guard let dynamic = information[kSecCodeInfoStatus as String] as? UInt32 else { preconditionFailure("Dynamic signing information of \(rawValue) holds no status") }
            var location: CFURL?
            let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
            guard let location else { throw refusal(of: rawValue, located, nil) }
            return RunningCode(identifier: identifier, status: SecCodeStatus(rawValue: dynamic), location: location as URL)
        }
    }

    package func runsInstalledCode() throws(ProcessFailure) -> Bool {
        try withCode { (running: SecCode) throws(ProcessFailure) -> Bool in
            var error: Unmanaged<CFError>?
            let status: OSStatus = unsafe SecCodeCheckValidityWithErrors(running, SecCSFlags(rawValue: kSecCSStrictValidate), nil, &error)
            let failure: CFError? = unsafe error?.takeRetainedValue()
            return switch status {
                case errSecSuccess: true
                case errSecCSStaticCodeChanged: false
                case let status: throw refusal(of: rawValue, status, failure)
            }
        }
    }

    package func satisfies(_ requirement: ProcessCodeRequirement) throws(ProcessFailure) -> Bool {
        let task: SecTask = try securityTask()
        do {
            return try SecTaskValidateForRequirement(task: task, requirement: requirement)
        } catch ConstraintError.taskIsNoLongerValid {
            throw absence
        } catch {
            throw ProcessFailure(subject: rawValue, error)
        }
    }

    package func satisfies(_ requirement: OnDiskCodeRequirement) throws(ProcessFailure) -> Bool {
        let result: ValidationResult = try withCode { (running: SecCode) -> ValidationResult in
            SecCodeCheckValidityWithOnDiskRequirement(code: running, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement)
        }
        return try Self.evaluate(result, of: rawValue)
    }

    package func entitlements(_ keys: [String]) throws(ProcessFailure) -> [String: JSONValue] {
        let task: SecTask = try securityTask()
        var error: Unmanaged<CFError>?
        let values: CFDictionary? = unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, &error)
        let failure: CFError? = unsafe error?.takeRetainedValue()
        if values == nil, let failure { throw ProcessFailure(subject: rawValue, reason: .system(Errno(rawValue: Int32(CFErrorGetCode(failure))))) }
        return try decode(entitlements: values, of: rawValue)
    }

    private static func staticCode(at executable: FilePath) throws(ProcessFailure) -> SecStaticCode {
        var code: SecStaticCode?
        let created: OSStatus = unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], &code)
        guard let code else { throw refusal(of: executable.string, created, nil) }
        return code
    }

    private static func evaluate(_ result: ValidationResult, of subject: String) throws(ProcessFailure) -> Bool {
        guard result.signatureIsValid else { throw refusal(of: subject, result.failureReason, nil) }
        return result.requirementMatched
    }

    private func withCode<Value>(_ body: (SecCode) throws(ProcessFailure) -> Value) throws(ProcessFailure) -> Value {
        try read(exited: absence) { () throws(ProcessFailure) -> Value in
            var code: SecCode?
            let found: OSStatus =
                if pid == getpid() { unsafe SecCodeCopySelf([], &code) } else { unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) }
            guard let code else { throw refusal(of: rawValue, found, nil) }
            return try body(code)
        }
    }

    private func securityTask() throws(ProcessFailure) -> SecTask {
        guard let task = try SecTaskCreateWithAuditToken(nil, auditToken()) else { throw ProcessFailure(subject: rawValue, reason: .system(.noMemory)) }
        return task
    }
}

package struct SigningInformation: Sendable {
    package let identifier: String
    package let teamIdentifier: String?
    package let bundleIdentifier: String?
    package let location: URL
    package let flags: SecCodeSignatureFlags
    package let entitlements: [String: JSONValue]
    package let cdHashes: [Data]
    package let unique: Data
    package let stapledNotarizationTicket: Data?
}

extension SigningInformation {
    init?(_ code: SecStaticCode, subject: String) throws(ProcessFailure) {
        var copied: CFDictionary?
        let status: OSStatus = unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation), &copied)
        guard let information = copied as? [String: Any] else { throw refusal(of: subject, status, nil) }
        guard let identifier = information[kSecCodeInfoIdentifier as String] as? String, let flags = information[kSecCodeInfoFlags as String] as? UInt32,
            let cdHashes = information[kSecCodeInfoCdHashes as String] as? [Data], let unique = information[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        var location: CFURL?
        let located: OSStatus = unsafe SecCodeCopyPath(code, [], &location)
        guard let location else { throw refusal(of: subject, located, nil) }
        try self.init(
            identifier: identifier,
            teamIdentifier: information[kSecCodeInfoTeamIdentifier as String] as? String,
            bundleIdentifier: (information[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String,
            location: location as URL,
            flags: SecCodeSignatureFlags(rawValue: flags),
            entitlements: decode(entitlements: information[kSecCodeInfoEntitlementsDict as String], of: subject),
            cdHashes: cdHashes,
            unique: unique,
            stapledNotarizationTicket: information[kSecCodeInfoStapledNotarizationTicket as String] as? Data,
        )
    }
}

package struct RunningCode: Sendable {
    package let identifier: String?
    package let status: SecCodeStatus
    package let location: URL
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func refusal(of subject: String, _ status: OSStatus, _ error: CFError?) -> ProcessFailure {
    ProcessFailure(subject: subject, reason: .security(ProcessFailure.Status(security: status), error.map { (error: CFError) -> NSError in error as NSError }))
}

private func decode(entitlements: Any?, of subject: String) throws(ProcessFailure) -> [String: JSONValue] {
    do {
        return try PropertyListDecoder().decode([String: JSONValue].self, from: PropertyListSerialization.data(fromPropertyList: entitlements ?? [String: Any](), format: .binary, options: 0))
    } catch {
        throw ProcessFailure(subject: subject, error)
    }
}
