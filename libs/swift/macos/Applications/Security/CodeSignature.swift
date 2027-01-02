internal import CasePathsCore
internal import CryptoKit
public import Darwin
public import Encoding
internal import Files
public import Foundation
public import LightweightCodeRequirements
public import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct CodeRequirement: Hashable, Sendable {
    public let data: Data
    public let text: String

    public init(_ text: String) throws(SecurityError) {
        let (compiled, error) = reported { errors in copied { requirement in unsafe SecRequirementCreateWithStringAndErrors(text as CFString, [], errors, requirement) } }
        try SecurityError.require(compiled.result == errSecSuccess, SecurityError(compiled.result, cause: error))
        try self.init(SecurityError.require(compiled.value, or: .invalidData))
    }

    public init(_ data: Data) throws(SecurityError) {
        let requirement: SecRequirement = try copy { unsafe SecRequirementCreateWithData(data as CFData, [], $0) }
        try self.init(requirement)
    }

    public init(_ requirement: SecRequirement) throws(SecurityError) {
        let data: CFData = try copy { unsafe SecRequirementCopyData(requirement, [], $0) }
        let text: CFString = try copy { unsafe SecRequirementCopyString(requirement, [], $0) }
        (self.data, self.text) = (data as Data, text as String)
    }

    public var compiled: SecRequirement { get throws(SecurityError) { try copy { unsafe SecRequirementCreateWithData(data as CFData, [], $0) } } }
}

public struct CodeSignature: Equatable, Sendable {
    public enum Slice: Equatable, Sendable {
        case processor(cpu_type_t, subtype: cpu_subtype_t? = nil)
        case named(String)
        case offset(UInt64)

        var attributes: [CFString: Any] {
            switch self {
            case .processor(let type, let subtype?): [kSecCodeAttributeArchitecture: type, kSecCodeAttributeSubarchitecture: subtype]
            case .processor(let type, nil): [kSecCodeAttributeArchitecture: type]
            case .named(let name): [kSecCodeAttributeArchitecture: name]
            case .offset(let offset): [kSecCodeAttributeUniversalFileOffset: offset]
            }
        }
    }

    public struct Certificate: Equatable, Sendable {
        public let commonName: String?
        public let summary: String
        public let data: Data
        public var sha256: Data { Data(SHA256.hash(data: data)) }
        public let validity: Range<Date>?

        init(_ certificate: SecCertificate) {
            commonName = copied { unsafe SecCertificateCopyCommonName(certificate, $0) }.value as String?
            summary = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
            data = SecCertificateCopyData(certificate) as Data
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

        public func value<Value: Decodable>(_ type: Value.Type, forKey key: String) throws(SecurityError) -> Value? {
            try SecurityError.catching(values[key]?.decoded(as: type)) { (_: CodingError) in .invalidData }
        }
    }

    public let identifier: String
    public let teamIdentifier: String?
    public let bundleIdentifier: String?
    public let location: URL
    public let executable: URL?
    public let format: String?
    public let source: String?
    public let requirements: String?
    public let requirementData: Data?
    public let entitlementData: Data?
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
    public let designatedRequirement: CodeRequirement
    public let certificates: [Certificate]
    public let timestamp: Date?
    public let signingTime: Date?
    public var signed: SigningDate? { timestamp.map(SigningDate.certified) ?? signingTime.map(SigningDate.stated) }
    public let isPlatform: Bool
    public let notarizationTicket: Data?
}

extension CodeSignature {
    public init?(of file: FilePath, matching requirement: OnDiskCodeRequirement? = nil, slice: Slice? = nil, version: String? = nil, flags: SecCSFlags = []) async throws(SecurityError) {
        let signature = try await blocking { () throws(SecurityError) -> Self? in
            let code = try Self.code(at: file, slice: slice, version: version)
            let matches = try requirement.map { requirement throws(SecurityError) in try SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement).isMatched }
            return try matches == false ? nil : Self(reading: code, flags: flags)
        }
        switch signature {
        case let signature?: self = signature
        case nil: return nil
        }
    }

    init(validated code: @autoclosure () throws(SecurityError) -> SecStaticCode, _ validity: (result: OSStatus, error: CFError?), flags: SecCSFlags) throws(SecurityError) {
        try SecurityError.require(validity.result == errSecSuccess, SecurityError(validity.result, cause: validity.error))
        self = try SecurityError.require(Self(reading: code(), flags: flags), or: SecurityError(errSecCSUnsigned))
    }

    init?(reading code: SecStaticCode, flags: SecCSFlags) throws(SecurityError) {
        let slots = flags.intersection([.useClassicalSignature, .usePostQuantumSignature])
        let network = flags.intersection([.noNetworkAccess, SecCSFlags(rawValue: kSecCSAllowNetworkAccess), .enforceRevocationChecks])
        let options = network.union([SecCSFlags(rawValue: kSecCSBasicValidateOnly), slots])
        let platform = try SecurityError.catching { try OnDiskCodeRequirement.allOf { ValidationCategory(.platform) } }
        let validity = SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: options, requirement: platform)
        let isPlatform: Bool
        switch validity.failureReason {
        case errSecCSUnsigned: return nil
        default: isPlatform = try validity.isMatched
        }
        let request = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation)
        let fields = try code.signingInformation(request.union(slots))
        let requirement: SecRequirement = try copy { unsafe SecCodeCopyDesignatedRequirement(code, slots, $0) }
        try self.init(fields, location: code.location, designatedRequirement: CodeRequirement(requirement), isPlatform: isPlatform)
    }

    init(_ fields: [String: Any], location: URL, designatedRequirement: CodeRequirement, isPlatform: Bool) throws(SecurityError) {
        func required<Value>(_ key: CFString) throws(SecurityError) -> Value { try SecurityError.require(fields.securityAttribute(key), or: .invalidData) }
        self.location = location
        self.designatedRequirement = designatedRequirement
        self.isPlatform = isPlatform
        identifier = try required(kSecCodeInfoIdentifier)
        executable = try fields.securityAttribute(kSecCodeInfoMainExecutable)
        format = try fields.securityAttribute(kSecCodeInfoFormat)
        source = try fields.securityAttribute(kSecCodeInfoSource)
        requirements = try fields.securityAttribute(kSecCodeInfoRequirements)
        requirementData = try fields.securityAttribute(kSecCodeInfoRequirementData)
        entitlementData = try fields.securityAttribute(kSecCodeInfoEntitlements)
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
        timestamp = try fields.securityAttribute(kSecCodeInfoTimestamp)
        signingTime = try fields.securityAttribute(kSecCodeInfoTime)
        notarizationTicket = try fields.securityAttribute(kSecCodeInfoStapledNotarizationTicket)
    }

    public var processRequirement: ProcessCodeRequirement {
        get throws(SecurityError) {
            try SecurityError.catching {
                try ProcessCodeRequirement.allOf {
                    SigningIdentifier(identifier)
                    switch teamIdentifier {
                    case let team?:
                        TeamIdentifier(team)
                        ValidationCategory.in(.platform, .testflight, .development, .appStore, .enterprise, .developerID)
                    case nil where isPlatform: ValidationCategory(.platform)
                    case nil: CodeDirectoryHash(uniqueHash)
                    }
                }
            }
        }
    }

    @discardableResult public static func validate(
        _ file: FilePath, against requirement: CodeRequirement? = nil, slice: Slice? = nil, version: String? = nil, flags: SecCSFlags = .standardValidation
    ) async throws(SecurityError) -> Self {
        try await blocking { () throws(SecurityError) in
            let (code, compiled) = try (code(at: file, slice: slice, version: version), requirement?.compiled)
            return try Self(validated: code, reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, compiled, $0) }, flags: flags)
        }
    }

    public static func satisfies(
        _ file: FilePath, _ requirement: OnDiskCodeRequirement, slice: Slice? = nil, version: String? = nil, flags: SecCSFlags = .standardValidation
    ) async throws(SecurityError) -> Bool {
        try await blocking { () throws(SecurityError) in
            let code = try Self.code(at: file, slice: slice, version: version)
            return try SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: flags, requirement: requirement).isMatched
        }
    }

    public static func code(at file: FilePath, slice: Slice? = nil, version: String? = nil) throws(SecurityError) -> SecStaticCode {
        var attributes = slice?.attributes ?? [:]
        attributes[kSecCodeAttributeBundleVersion] = version
        return try copy { unsafe SecStaticCodeCreateWithPathAndAttributes(file.url.resolvingSymlinksInPath() as CFURL, [], attributes as CFDictionary, $0) }
    }
}

extension CodeSignature.Entitlements {
    init(_ dictionary: Any?) throws(SecurityError) {
        values =
            try dictionary.map { value throws(SecurityError) in
                let decoded = try SecurityError.catching(JSONValue(foundation: value)) { (_: CodingError) in .invalidData }
                return try SecurityError.require(decoded.object, or: .invalidData)
            } ?? [:]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SecStaticCode {
    public func signingInformation(_ flags: SecCSFlags) throws(SecurityError) -> [String: Any] {
        let information: CFDictionary = try copy { unsafe SecCodeCopySigningInformation(self, flags, $0) }
        return try SecurityError.require(information as? [String: Any], or: .invalidData)
    }

    var location: URL {
        get throws(SecurityError) {
            let path: CFURL = try copy { unsafe SecCodeCopyPath(self, [], $0) }
            return path as URL
        }
    }
}

extension ValidationResult {
    var isMatched: Bool {
        get throws(SecurityError) {
            try SecurityError.require(signatureIsValid, SecurityError(failureReason))
            return requirementMatched
        }
    }
}

extension SecCSFlags {
    public static let strictValidate = Self(rawValue: kSecCSStrictValidate)
    public static let standardValidation = Self(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
}
