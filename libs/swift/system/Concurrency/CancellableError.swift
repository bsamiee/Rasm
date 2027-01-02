public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol CancellableError: Error {
    static var cancelled: Self { get }

    var isCancellation: Bool { get }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CancellableError {
    public static func checkCancellation() throws(Self) { do { try Task.checkCancellation() } catch { throw .cancelled } }

    public var isCancellation: Bool { (self as NSError).code == (Self.cancelled as NSError).code }
}

extension CancellableError where Self: Equatable { public var isCancellation: Bool { self == .cancelled } }

extension CancellationError: CancellableError { public static var cancelled: Self { Self() } }

extension CocoaError: CancellableError {
    public static var cancelled: Self { Self(.userCancelled) }

    public var isCancellation: Bool { code == .userCancelled }
}

extension Error { public var isCancellation: Bool { (self as? any CancellableError)?.isCancellation == true } }
