// --- [TYPES] ---------------------------------------------------------------------------

public protocol CancellableError: Error { static var cancelled: Self { get } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CancellableError { public static func checkCancellation() throws(Self) { do { try Task.checkCancellation() } catch { throw .cancelled } } }

extension CancellationError: CancellableError { public static var cancelled: Self { Self() } }
