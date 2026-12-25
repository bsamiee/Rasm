internal import CoreFoundation
internal import CryptoKit
public import Encoding
public import Foundation
public import LightweightCodeRequirements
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
            return try Self(validated: code, reported { unsafe SecStaticCodeCheckValidityWithErrors(code, flags, nil, $0) })
        }
    }

    public static func satisfies(_ file: FilePath, _ requirement: OnDiskCodeRequirement, flags: SecCSFlags = .standardValidation) async throws(ApplicationError) -> Bool {
        try await blocking { () throws(ApplicationError) in try SecStaticCodeCheckValidityWithOnDiskRequirement(code: code(at: file), flags: flags, requirement: requirement).isMatched }
    }

    private static func code(at file: FilePath) throws(ApplicationError) -> SecStaticCode { try copy { unsafe SecStaticCodeCreateWithPath(URL(filePath: file.string) as CFURL, [], $0) } }

    // --- [READING]

    init(validated code: SecStaticCode, _ validity: (result: OSStatus, error: CFError?)) throws(ApplicationError) {
        switch try (validity.result, validity.result == errSecSuccess ? Self(reading: code) : nil) {
        case (errSecSuccess, let signature?): self = signature
        case (errSecSuccess, nil): throw .init(security: errSecCSUnsigned)
        case (let status, _): throw .init(security: status, error: validity.error)
        }
    }

    init?(reading code: SecStaticCode) throws(ApplicationError) {
        let information: CFDictionary = try copy { signing in
            unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation | kSecCSRequirementInformation), signing)
        }
        let location: CFURL = try copy { unsafe SecCodeCopyPath(code, [], $0) }
        let designated = copied { unsafe SecCodeCopyDesignatedRequirement(code, [], $0) }.value.flatMap { requirement in copied { unsafe SecRequirementCopyString(requirement, [], $0) }.value }
        let anchor: SecRequirement = try copy { unsafe SecRequirementCreateWithString("anchor apple" as CFString, [], $0) }
        let directory = SecCSFlags(rawValue: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)
        try self.init(
            information as? [String: Any] ?? [:], location: location as URL, designatedRequirement: designated as String?,
            isApple: SecStaticCodeCheckValidityWithErrors(code, directory, anchor, nil) == errSecSuccess)
    }

    init?(_ fields: [String: Any], location: URL, designatedRequirement: String?, isApple: Bool) throws(ApplicationError) {
        let signature: (identifier: String?, flags: UInt32?, cdHashes: [Data]?, uniqueHash: Data?) = (
            fields[kSecCodeInfoIdentifier as String] as? String, fields[kSecCodeInfoFlags as String] as? UInt32, fields[kSecCodeInfoCdHashes as String] as? [Data],
            fields[kSecCodeInfoUnique as String] as? Data
        )
        switch signature {
        case (let identifier?, let flags?, let cdHashes?, let uniqueHash?):
            try self.init(
                identifier: identifier, teamIdentifier: fields[kSecCodeInfoTeamIdentifier as String] as? String,
                bundleIdentifier: (fields[kSecCodeInfoPList as String] as? [String: Any])?[kCFBundleIdentifierKey as String] as? String, location: location,
                flags: SecCodeSignatureFlags(rawValue: flags), entitlements: Entitlements(fields[kSecCodeInfoEntitlementsDict as String]), cdHashes: cdHashes, uniqueHash: uniqueHash,
                designatedRequirement: designatedRequirement, certificates: (fields[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []).map(Certificate.init),
                signed: (fields[kSecCodeInfoTimestamp as String] as? Date).map(SigningDate.certified) ?? (fields[kSecCodeInfoTime as String] as? Date).map(SigningDate.stated), isApple: isApple,
                notarizationTicket: fields[kSecCodeInfoStapledNotarizationTicket as String] as? Data)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): return nil
        }
    }
}

extension CodeSignature.Entitlements {
    init(_ dictionary: Any?) throws(ApplicationError) {
        switch try dictionary.map({ value throws(ApplicationError) in try Self.json(value) }) {
        case nil: values = [:]
        case .object(let fields): values = fields
        case .null, .bool, .integer, .unsignedInteger, .number, .string, .array: throw .invalidData
        }
    }

    private static let maximumDepth = 128

    private static func json(_ value: Any, depth: Int = 0) throws(ApplicationError) -> JSONValue {
        switch value {
        case _ where depth > maximumDepth: throw .invalidData
        case is NSNull: .null
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber where CFNumberIsFloatType(number): .number(number.doubleValue)
        case let number as NSNumber: number.compare(NSNumber(value: Int64.max)) == .orderedDescending ? .unsignedInteger(UInt128(number.uint64Value)) : .integer(Int128(number.int64Value))
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        case let data as Data: .string(data.base64EncodedString())
        case let items as [Any]: .array(try items.map { item throws(ApplicationError) in try json(item, depth: depth + 1) })
        case let fields as [String: Any]: .object(try fields.mapValues { field throws(ApplicationError) in try json(field, depth: depth + 1) })
        default: throw .invalidData
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ValidationResult {
    var isMatched: Bool {
        get throws(ApplicationError) {
            switch signatureIsValid {
            case true: requirementMatched
            case false: throw .init(security: failureReason)
            }
        }
    }
}
