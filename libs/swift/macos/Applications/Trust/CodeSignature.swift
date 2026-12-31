internal import CasePathsCore
internal import CryptoKit
public import Encoding
internal import Files
public import Foundation
public import LightweightCodeRequirements
public import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct CodeSignature: Equatable, Sendable {
    public struct Certificate: Equatable, Sendable {
        public let commonName: String?
        public let summary: String
        public let sha256: Data
        public let validity: Range<Date>?

        init(_ certificate: SecCertificate) {
            commonName = copied { unsafe SecCertificateCopyCommonName(certificate, $0) }.value as String?
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            sha256 = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
            validity = Self.validity(from: SecCertificateCopyNotValidBeforeDate(certificate) as Date?, until: SecCertificateCopyNotValidAfterDate(certificate) as Date?)
        }

        static func validity(from start: Date?, until end: Date?) -> Range<Date>? {
            switch (start, end) {
            case (let start?, let end?) where start <= end: start..<end
            default: nil
            }
        }
    }

    public enum SigningDate: Equatable, Sendable {
        case certified(Date)
        case stated(Date)
    }

    public struct Entitlements: Equatable, Sendable {
        public let values: [String: JSONValue]

        public init(values: [String: JSONValue]) { self.values = values }
        public func bool(_ key: String) -> Bool? { values[key]?[case: \.bool] }
        public func string(_ key: String) -> String? { values[key]?[case: \.string] }
        public func strings(_ key: String) -> [String]? { values[key]?[case: \.array]?.compactMap { $0[case: \.string] } }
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
    public let signed: SigningDate?
    public let isApple: Bool
    public let notarizationTicket: Data?
}

extension CodeSignature {

    // --- [FILES]

    public init?(of file: FilePath) async throws(ApplicationError) {
        switch try await blocking({ () throws(ApplicationError) in try Self(reading: Self.code(at: file)) }) {
        case let signature?: self = signature
        case nil: return nil
        }
    }

    @discardableResult public static func validate(_ file: FilePath, flags: SecCSFlags = .standardValidation) async throws(ApplicationError) -> Self {
        try await blocking { () throws(ApplicationError) in
            let code = try code(at: file)
            return try Self(validated: code, reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) }, flags: flags)
        }
    }

    public static func satisfies(_ file: FilePath, _ requirement: OnDiskCodeRequirement, flags: SecCSFlags = .standardValidation) async throws(ApplicationError) -> Bool {
        try await blocking { () throws(ApplicationError) in try SecStaticCodeCheckValidityWithOnDiskRequirement(code: code(at: file), flags: flags, requirement: requirement).isMatched }
    }

    private static func code(at file: FilePath) throws(ApplicationError) -> SecStaticCode { try copy { unsafe SecStaticCodeCreateWithPath(file.url.resolvingSymlinksInPath() as CFURL, [], $0) } }

    // --- [READING]

    init(validated code: SecStaticCode, _ validity: (result: OSStatus, error: CFError?), flags: SecCSFlags = []) throws(ApplicationError) {
        try ApplicationError.require(validity.result == errSecSuccess, .init(security: validity.result, error: validity.error))
        self = try ApplicationError.require(Self(reading: code, flags: flags), or: .init(security: errSecCSUnsigned))
    }

    init?(reading code: SecStaticCode, flags: SecCSFlags = []) throws(ApplicationError) {
        let slots = flags.intersection([.useClassicalSignature, .usePostQuantumSignature])
        let information: CFDictionary = try copy { signing in
            unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation).union(slots), signing)
        }
        let fields = try ApplicationError.require(information as? [String: Any], or: .invalidData)
        switch fields[kSecCodeInfoIdentifier as String] {
        case .some:
            let location: CFURL = try copy { unsafe SecCodeCopyPath(code, [], $0) }
            let designated = copied { unsafe SecCodeCopyDesignatedRequirement(code, [], $0) }.value.flatMap { requirement in copied { unsafe SecRequirementCopyString(requirement, [], $0) }.value }
            let anchor: SecRequirement = try copy { unsafe SecRequirementCreateWithString("anchor apple" as CFString, [], $0) }
            let directory = SecCSFlags(rawValue: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)
            let isApple = SecStaticCodeCheckValidityWithErrors(code, directory, anchor, nil) == errSecSuccess
            try self.init(fields, location: location as URL, designatedRequirement: designated as String?, isApple: isApple)
        case nil: return nil
        }
    }

    init(_ fields: [String: Any], location: URL, designatedRequirement: String?, isApple: Bool) throws(ApplicationError) {
        func required<Value>(_ key: CFString) throws(ApplicationError) -> Value { try ApplicationError.require(fields[key as String] as? Value, or: .invalidData) }
        try self.init(
            identifier: required(kSecCodeInfoIdentifier), teamIdentifier: fields[kSecCodeInfoTeamIdentifier as String] as? String,
            bundleIdentifier: (fields[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String, location: location,
            flags: SecCodeSignatureFlags(rawValue: required(kSecCodeInfoFlags)), entitlements: Entitlements(fields[kSecCodeInfoEntitlementsDict as String]), cdHashes: required(kSecCodeInfoCdHashes),
            uniqueHash: required(kSecCodeInfoUnique), designatedRequirement: designatedRequirement,
            certificates: (fields[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []).map(Certificate.init),
            signed: (fields[kSecCodeInfoTimestamp as String] as? Date).map(SigningDate.certified) ?? (fields[kSecCodeInfoTime as String] as? Date).map(SigningDate.stated), isApple: isApple,
            notarizationTicket: fields[kSecCodeInfoStapledNotarizationTicket as String] as? Data)
    }
}

extension CodeSignature.Entitlements {
    init(_ dictionary: Any?) throws(ApplicationError) { values = try ApplicationError.require((try? JSONValue(foundation: dictionary ?? [String: Any]()))?[case: \.object], or: .invalidData) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ValidationResult {
    var isMatched: Bool {
        get throws(ApplicationError) {
            try ApplicationError.require(signatureIsValid, .init(security: failureReason))
            return requirementMatched
        }
    }
}
