internal import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowTransactionOperation: Sendable {
    case alpha(CGWindowID, Float)
    case transform(CGWindowID, CGAffineTransform, flags: Int32 = 0)
    case order(CGWindowID, relativeTo: CGWindowID = kCGNullWindowID, placement: NSWindow.OrderingMode)
    case move(CGWindowID, to: CGPoint)
    case shape(CGWindowID, CGRect)
    case cornerRadius(CGWindowID, Double)
    case level(CGWindowID, Int32)

    fileprivate func stage(in transaction: SLSTransaction) throws(WindowServerError) -> Void? {
        switch self {
        case .alpha(_, let alpha) where !(0...1).contains(alpha): throw .invalidValue(.number(Double(alpha)))
        case .alpha(let window, let alpha): SLSTransactionSetWindowAlpha?(transaction, window, alpha)
        case .transform(let window, let transform, let flags): withUnsafePointer(to: transform) { matrix in unsafe SLSTransactionSetWindowTransform?(transaction, window, 0, flags, matrix) }
        case .order(let window, let other, let placement): SLSTransactionOrderWindow?(transaction, window, Int32(placement.rawValue), other)
        case .move(let window, let origin): SLSTransactionMoveWindowWithGroup?(transaction, window, origin)
        case .shape(let window, let bounds): try SLSTransactionSetWindowShape?(transaction, window, WindowTransaction.region(bounds))
        case .cornerRadius(let window, let radius): SLSTransactionSetWindowCornerRadius?(transaction, window, radius)
        case .level(let window, let level): SLSTransactionSetWindowLevel?(transaction, window, level)
        }
    }
}

final class WindowTransaction: Sendable {
    struct Batch: Sendable {
        let operations: [WindowTransactionOperation]
        let synchronous: Bool

        init?(_ operations: [WindowTransactionOperation], synchronous: Bool) {
            switch operations.first {
            case nil: return nil
            case .some: (self.operations, self.synchronous) = (operations, synchronous)
            }
        }

        func submit(within scope: WindowTransaction?, commit: (Self) throws(WindowServerError) -> Void) throws(WindowServerError) {
            switch scope {
            case let scope?: try scope.stage(self)
            case nil: try commit(self)
            }
        }
    }

    private let staged: Mutex<(operations: [WindowTransactionOperation], synchronous: Bool)?>

    init(synchronous: Bool) { staged = Mutex(([], synchronous)) }

    private func stage(_ batch: Batch) throws(WindowServerError) {
        try staged.withLock { held throws(WindowServerError) in
            let earlier = try WindowServerError.require(held, or: .notOpen)
            held = (earlier.operations + batch.operations, earlier.synchronous || batch.synchronous)
        }
    }

    func close() -> Batch? { staged.withLock { $0.take() }.flatMap { operations, synchronous in Batch(operations, synchronous: synchronous) } }

    // --- [SUBMISSION]

    static func region(_ bounds: CGRect) throws(WindowServerError) -> CGSRegion {
        var region: Unmanaged<CGSRegion>?
        let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect?(rect, &region) } ?? .notImplemented
        let created = unsafe region?.takeRetainedValue()
        try WindowServerError.check(status)
        return try WindowServerError.require(created, or: .init(CGError.failure))
    }

    static func commit(_ operations: [WindowTransactionOperation], on connection: Int32, synchronous: Bool) throws(WindowServerError) {
        let commit = try WindowServerError.require(SLSTransactionCommit, or: .init(CGError.notImplemented))
        let transaction = try WindowServerError.require(unsafe SLSTransactionCreate?(connection)?.takeRetainedValue(), or: .init(CGError.notImplemented))
        try operations.forEach { operation throws(WindowServerError) in try WindowServerError.require(operation.stage(in: transaction), or: .init(CGError.notImplemented)) }
        let faded = operations.fadedWindows.lazy.filter { window in WindowRecord.owner(of: window, on: connection) == connection && isOpaque(window, on: connection) }
        let changes = chain(
            faded.map { window in SLSSetWindowOpacity?(connection, window, false) ?? CGError.notImplemented }, CollectionOfOne(()).lazy.map { commit(transaction, synchronous ? 1 : 0) })
        let failure = zip(0..., changes).first { change in change.1 != .success }
        try failure.map { earlier, status in WindowServerError.submission(status, after: earlier) }?.raise()
    }

    private static func isOpaque(_ window: CGWindowID, on connection: Int32) -> Bool {
        var opaque = true
        return unsafe SLSGetWindowOpacity?(connection, window, &opaque) != .success || opaque
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [WindowTransactionOperation] {
    fileprivate var fadedWindows: [CGWindowID] {
        reversed().compactMap { operation -> (window: CGWindowID, alpha: Float)? in
            switch operation {
            case .alpha(let window, let alpha): (window, alpha)
            case .transform, .order, .move, .shape, .cornerRadius, .level: nil
            }
        }.uniqued(on: \.window).filter { $0.alpha < 1 }.map(\.window)
    }
}

extension WindowServerError {
    fileprivate static func submission(_ status: CGError, after changes: Int) -> Self {
        switch (status, changes) {
        case (.cannotComplete, _): .unansweredMayHaveRun
        case (_, 0): Self(status)
        default: Self.unansweredMayHaveRun.adding([Self(status)])
        }
    }
}

extension ServerConnection {
    public func setAlpha(_ alpha: Float, for window: WindowRecord, synchronous: Bool = false) throws(WindowServerError) {
        try WindowServerError.require((0...1).contains(alpha), .invalidValue(.number(Double(alpha))))
        try performTransaction([.alpha(currentWindow(matching: window).id, alpha)], synchronous: synchronous)
    }
}
