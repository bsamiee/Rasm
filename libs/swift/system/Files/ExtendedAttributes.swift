import CoreServices
package import Encoding
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct Quarantine: Encodable, Hashable, Sendable {
    package enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        package init?(rawValue: String) {
            guard let kind = Self.allCases.first(where: { kind in kind.rawValue == rawValue }) else { return nil }
            self = kind
        }

        package var rawValue: String {
            let constant: CFString =
                switch self {
                    case .webDownload: kLSQuarantineTypeWebDownload
                    case .otherDownload: kLSQuarantineTypeOtherDownload
                    case .emailAttachment: kLSQuarantineTypeEmailAttachment
                    case .instantMessageAttachment: kLSQuarantineTypeInstantMessageAttachment
                    case .calendarEventAttachment: kLSQuarantineTypeCalendarEventAttachment
                    case .otherAttachment: kLSQuarantineTypeOtherAttachment
                }
            return constant as String
        }
    }

    package let type: Lenient<Kind>?
    package let agentName: String?
    package let timeStamp: Date?
}

extension Quarantine {
    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map { type in Lenient(rawValue: type) },
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    // --- [OPTIONS]

    package struct ExtendedAttributeOptions: OptionSet, Sendable {
        package static let create = Self(rawValue: XATTR_CREATE)
        package static let replace = Self(rawValue: XATTR_REPLACE)
        package static let showCompression = Self(rawValue: XATTR_SHOWCOMPRESSION)

        package let rawValue: Int32

        package init(rawValue: Int32) {
            self.rawValue = rawValue
        }
    }

    // --- [ATTRIBUTES]

    package func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = []) throws(Errno) -> Data? {
        do throws(Errno) {
            return try unsafe Self.sized { buffer in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
        } catch  where error == .attributeNotFound {
            return nil
        }
    }

    package func extendedAttributeNames(options: ExtendedAttributeOptions = []) throws(Errno) -> [String] {
        let names: Data = try unsafe Self.sized { buffer in
            unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue)
        }
        return names.split(separator: 0).map { name in String(decoding: name, as: UTF8.self) }
    }

    package func setExtendedAttribute(_ name: String, to value: Data?, options: ExtendedAttributeOptions = []) throws(Errno) {
        let status: Int32 =
            switch value {
                case let value?:
                    unsafe value.withUnsafeBytes { buffer in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
                case nil: unsafe fremovexattr(rawValue, name, options.rawValue)
            }
        guard status == -1 else { return }
        let error = Errno(rawValue: errno)
        guard value == nil, error == .attributeNotFound else { throw error }
    }

    private static func sized(_ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        let size: Int = unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0))
        guard size != -1 else { throw Errno(rawValue: errno) }
        var value = Data(count: size)
        let filled: Int = unsafe value.withUnsafeMutableBytes(read)
        switch (filled, Errno(rawValue: errno)) {
            case (0..., _): return value.prefix(filled)
            case (_, .outOfRange): return try unsafe sized(read)
            case (_, let error): throw error
        }
    }
}
