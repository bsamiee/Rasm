internal import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Desktop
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
}

final class WindowTransaction: Sendable {
    private let staged: Mutex<(operations: [WindowTransactionOperation], synchronous: Bool)?>

    init(synchronous: Bool) { staged = Mutex(([], synchronous)) }

    func stage(_ operations: [WindowTransactionOperation], synchronous: Bool) throws(WindowServerError) {
        try staged.withLock { held throws(WindowServerError) in
            var batch = try WindowServerError.require(held.take(), or: .notOpen)
            batch.operations.append(contentsOf: operations)
            held = (batch.operations, batch.synchronous || synchronous)
        }
    }

    func close() -> (operations: [WindowTransactionOperation], synchronous: Bool) { staged.withLock { $0.take() } ?? ([], false) }

    static func region(_ bounds: CGRect) throws(WindowServerError) -> CGSRegion {
        try WindowServerError.require(bounds.isFiniteNonEmpty && bounds.size.isPositiveFinite, .invalidValue(.rect(bounds)))
        var region: Unmanaged<CGSRegion>?
        let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect?(rect, &region) } ?? .notImplemented
        let created = unsafe region?.takeRetainedValue()
        try WindowServerError.check(status)
        return try WindowServerError.require(created, or: .init(CGError.failure))
    }

    static func commit(_ operations: some BidirectionalCollection<WindowTransactionOperation>, on connection: Int32, synchronous: Bool) throws(WindowServerError) {
        let missing = WindowServerError(CGError.notImplemented)
        let commit = try WindowServerError.require(SLSTransactionCommit, or: missing)
        let transaction = try WindowServerError.require(unsafe SLSTransactionCreate?(connection)?.takeRetainedValue(), or: missing)
        try operations.forEach { operation throws(WindowServerError) in
            switch operation {
            case .alpha(let window, let alpha):
                try WindowServerError.require((0...1).contains(alpha), .invalidValue(.number(Double(alpha))))
                try WindowServerError.require(SLSTransactionSetWindowAlpha, or: missing)(transaction, window, alpha)
            case .transform(let window, let matrix, let flags):
                try WindowServerError.require(matrix.a.isFinite && matrix.b.isFinite && matrix.c.isFinite && matrix.d.isFinite && matrix.tx.isFinite && matrix.ty.isFinite, .refused)
                let transform = try unsafe WindowServerError.require(SLSTransactionSetWindowTransform, or: missing)
                withUnsafePointer(to: matrix) { pointer in unsafe transform(transaction, window, 0, flags, pointer) }
            case .order(let window, let other, let placement): try WindowServerError.require(SLSTransactionOrderWindow, or: missing)(transaction, window, Int32(placement.rawValue), other)
            case .move(let window, let origin):
                try WindowServerError.require(origin.isFinite, .invalidValue(.rect(CGRect(origin: origin, size: .zero))))
                try WindowServerError.require(SLSTransactionMoveWindowWithGroup, or: missing)(transaction, window, origin)
            case .shape(let window, let bounds): try WindowServerError.require(SLSTransactionSetWindowShape, or: missing)(transaction, window, region(bounds))
            case .cornerRadius(let window, let radius):
                try WindowServerError.require(radius.isFinite && radius >= 0, .invalidValue(.number(radius)))
                try WindowServerError.require(SLSTransactionSetWindowCornerRadius, or: missing)(transaction, window, radius)
            case .level(let window, let level): try WindowServerError.require(SLSTransactionSetWindowLevel, or: missing)(transaction, window, level)
            }
        }
        let alphas = operations.reversed().lazy.compactMap { operation -> (window: CGWindowID, alpha: Float)? in
            switch operation {
            case .alpha(let window, let alpha): (window, alpha)
            case .transform, .order, .move, .shape, .cornerRadius, .level: nil
            }
        }
        let opacity = alphas.uniqued(on: \.window).compactMap { window, alpha -> CGError? in
            alpha < 1 && WindowRecord.owner(of: window, on: connection) == connection && isOpaque(window, on: connection) ? SLSSetWindowOpacity?(connection, window, false) ?? .notImplemented : nil
        }
        let submission = CollectionOfOne(transaction).lazy.map { commit($0, synchronous ? 1 : 0) }
        try chain(opacity, submission).enumerated().forEach { applied, status throws(WindowServerError) in
            try WindowServerError.catching(try WindowServerError.checkSubmission(status)) { (error: WindowServerError) in applied == 0 ? error : error.afterSubmission }
        }
    }

    private static func isOpaque(_ window: CGWindowID, on connection: Int32) -> Bool {
        var opaque = true
        return unsafe SLSGetWindowOpacity?(connection, window, &opaque) != .success || opaque
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func setAlpha(_ alpha: Float, for window: WindowRecord, synchronous: Bool = false) throws(WindowServerError) {
        try WindowServerError.require((0...1).contains(alpha), .invalidValue(.number(Double(alpha))))
        try performTransaction([.alpha(currentWindow(matching: window).id, alpha)], synchronous: synchronous)
    }
}
