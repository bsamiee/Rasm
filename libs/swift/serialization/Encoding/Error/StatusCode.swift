public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol StatusCode: CustomNSError, CustomStringConvertible, Hashable, Sendable {
    associatedtype Code: Hashable, Sendable

    var code: Code { get }
    var name: String { get }
}

extension StatusCode {
    public var description: String { name }

    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name] }
}

extension StatusCode where Code: BinaryInteger { public var errorCode: Int { Int(truncatingIfNeeded: code) } }

extension StatusCode where Code: RawRepresentable, Code.RawValue: BinaryInteger { public var errorCode: Int { Int(truncatingIfNeeded: code.rawValue) } }
