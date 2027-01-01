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

        public func bool(_ key: String) -> Bool? { values[key]?.bool }
        public func string(_ key: String) -> String? { values[key]?.string }
        public func strings(_ key: String) -> [String]? { values[key]?.array?.compactMap(\.string) }
    }

    public let identifier: String
    public let teamIdentifier: String?
    public let bundleIdentifier: String?
    public let location: URL
    public let flags: SecCodeSignatureFlags
    public let chosenSignature: Int?
    public let totalSignatures: Int?
    public let signerKeyIdentifier: Data?
    public let runtimeVersion: UInt32?
    public let platformIdentifier: UInt32?
    public let entitlements: Entitlements
    public let digestAlgorithms: [OpenEnum<SecCSDigestAlgorithm>]
    public let cdHashes: [Data]
    public let digestAlgorithm: OpenEnum<SecCSDigestAlgorithm>?
    public let uniqueHash: Data
    public let designatedRequirement: String?
    public let certificates: [Certificate]
    public let signed: SigningDate?
    public let isApple: Bool
    public let notarizationTicket: Data?
}

extension CodeSignature {
    private static let appleAnchor = Result { () throws(ApplicationError) -> Data in
        let requirement: SecRequirement = try copy { unsafe SecRequirementCreateWithString("anchor apple" as CFString, [], $0) }
        let data: CFData = try copy { unsafe SecRequirementCopyData(requirement, [], $0) }
        return data as Data
    }

    public init?(of file: FilePath, flags: SecCSFlags = []) async throws(ApplicationError) {
        switch try await blocking({ () throws(ApplicationError) in try Self(reading: Self.code(at: file), flags: flags) }) {
        case let signature?: self = signature
        case nil: return nil
        }
    }

    init(validated code: @autoclosure () throws(ApplicationError) -> SecStaticCode, _ validity: (result: OSStatus, error: CFError?), flags: SecCSFlags) throws(ApplicationError) {
        try ApplicationError.require(validity.result == errSecSuccess, .init(security: validity.result, error: validity.error))
        self = try ApplicationError.require(Self(reading: code(), flags: flags), or: .init(security: errSecCSUnsigned))
    }

    init?(reading code: SecStaticCode, flags: SecCSFlags) throws(ApplicationError) {
        let slots = flags.intersection([.useClassicalSignature, .usePostQuantumSignature])
        let options = flags.intersection([.noNetworkAccess, .allowNetworkAccess, .enforceRevocationChecks]).union([.basicValidateOnly, slots])
        let data = try Self.appleAnchor.get() as CFData
        let anchor: SecRequirement = try copy { unsafe SecRequirementCreateWithData(data, [], $0) }
        let isApple: Bool
        switch reported({ unsafe SecStaticCodeCheckValidityWithErrors(code, options, anchor, $0) }) {
        case (errSecCSUnsigned, _): return nil
        case let validity: isApple = try codeValidity(validity, mismatch: errSecCSReqFailed)
        }
        let request = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation)
        let fields = try code.signingInformation(request.union(slots))
        switch fields[kSecCodeInfoIdentifier as String] {
        case nil: return nil
        case .some:
            let designated = try fields[kSecCodeInfoDesignatedRequirement as String].map { value throws(ApplicationError) in
                let object = value as CFTypeRef
                try ApplicationError.require(CFGetTypeID(object) == SecRequirementGetTypeID(), .invalidData)
                let text: CFString = try copy { unsafe SecRequirementCopyString(unsafeDowncast(object, to: SecRequirement.self), [], $0) }
                return text as String
            }
            try self.init(fields, location: code.location, designatedRequirement: designated, isApple: isApple)
        }
    }

    init(_ fields: [String: Any], location: URL, designatedRequirement: String?, isApple: Bool) throws(ApplicationError) {
        func required<Value>(_ key: CFString) throws(ApplicationError) -> Value { try ApplicationError.require(fields.securityAttribute(key), or: .invalidData) }
        self.location = location
        self.designatedRequirement = designatedRequirement
        self.isApple = isApple
        identifier = try required(kSecCodeInfoIdentifier)
        teamIdentifier = try fields.securityAttribute(kSecCodeInfoTeamIdentifier)
        let plist: [String: Any]? = try fields.securityAttribute(kSecCodeInfoPList)
        bundleIdentifier = try plist?.securityAttribute(kCFBundleIdentifierKey)
        flags = try SecCodeSignatureFlags(rawValue: required(kSecCodeInfoFlags))
        chosenSignature = try fields.securityAttribute(kSecCodeInfoChosenSignature)
        totalSignatures = try fields.securityAttribute(kSecCodeInfoTotalSignatures)
        signerKeyIdentifier = try fields.securityAttribute(kSecCodeInfoSignerInfoSKID)
        runtimeVersion = try fields.securityAttribute(kSecCodeInfoRuntimeVersion)
        platformIdentifier = try fields.securityAttribute(kSecCodeInfoPlatformIdentifier)
        entitlements = try Entitlements(fields[kSecCodeInfoEntitlementsDict as String])
        let digest = OpenEnum<SecCSDigestAlgorithm>.init(rawValue:)
        let algorithms: [UInt32] = try fields.securityAttribute(kSecCodeInfoDigestAlgorithms) ?? []
        digestAlgorithms = algorithms.map(digest)
        digestAlgorithm = try fields.securityAttribute(kSecCodeInfoDigestAlgorithm).map(digest)
        cdHashes = try required(kSecCodeInfoCdHashes)
        uniqueHash = try required(kSecCodeInfoUnique)
        let chain: [SecCertificate] = try fields.securityAttribute(kSecCodeInfoCertificates) ?? []
        certificates = chain.map(Certificate.init)
        let timestamp: Date? = try fields.securityAttribute(kSecCodeInfoTimestamp)
        let time: Date? = try fields.securityAttribute(kSecCodeInfoTime)
        signed = timestamp.map(SigningDate.certified) ?? time.map(SigningDate.stated)
        notarizationTicket = try fields.securityAttribute(kSecCodeInfoStapledNotarizationTicket)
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
}

extension CodeSignature.Entitlements {
    init(_ dictionary: Any?) throws(ApplicationError) {
        values = try dictionary.map { value throws(ApplicationError) in try ApplicationError.require(Self.value(value).object, or: .invalidData) } ?? [:]
    }

    static func value(_ value: Any) throws(ApplicationError) -> JSONValue { try ApplicationError.catching(JSONValue(foundation: value)) { (_: CodingError) in .invalidData } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SecStaticCode {
    func signingInformation(_ flags: SecCSFlags) throws(ApplicationError) -> [String: Any] {
        let information: CFDictionary = try copy { unsafe SecCodeCopySigningInformation(self, flags, $0) }
        return try ApplicationError.require(information as? [String: Any], or: .invalidData)
    }

    var location: URL {
        get throws(ApplicationError) {
            let path: CFURL = try copy { unsafe SecCodeCopyPath(self, [], $0) }
            return path as URL
        }
    }
}

extension ValidationResult {
    var isMatched: Bool {
        get throws(ApplicationError) {
            try ApplicationError.require(signatureIsValid, .init(security: failureReason))
            return requirementMatched
        }
    }
}
