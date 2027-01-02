internal import AccessibilityControl
internal import Algorithms
public import AppKit
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum WindowTransactionOperation: Sendable {
    @MemberwiseInit(.public) public struct TransformOptions: OptionSet, Sendable { public let rawValue: Int32 }

    case alpha(CGWindowID, Float)
    case transform(CGWindowID, CGAffineTransform, flags: TransformOptions = [])
    case order(CGWindowID, relativeTo: CGWindowID = kCGNullWindowID, placement: NSWindow.OrderingMode)
    case move(CGWindowID, to: CGPoint)
    case shape(CGWindowID, CGRect)
    case cornerRadius(CGWindowID, Double)
    case level(CGWindowID, CGWindowLevel)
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
        return try WindowServerError.require(CGSRegion(rect: bounds), or: .init(CGError.failure))
    }

    static func commit(_ operations: some BidirectionalCollection<WindowTransactionOperation>, on connection: Int32, synchronous: Bool) throws(WindowServerError) {
        let transaction = try WindowServerError.require(SLSConnectionID(connection).createTransaction(), or: .init(CGError.notImplemented))
        try operations.forEach { operation throws(WindowServerError) in
            switch operation {
            case .alpha(let window, let alpha):
                try WindowServerError.require((0...1).contains(alpha), .invalidValue(.number(Double(alpha))))
                try WindowServerError.check(transaction.setWindowAlpha(window, alpha))
            case .transform(let window, let matrix, let flags):
                try WindowServerError.require(matrix.a.isFinite && matrix.b.isFinite && matrix.c.isFinite && matrix.d.isFinite && matrix.tx.isFinite && matrix.ty.isFinite, .refused)
                try WindowServerError.check(transaction.setWindowTransform(window, reserved: 0, flags: flags.rawValue, matrix))
            case .order(let window, let other, let placement): try WindowServerError.check(transaction.orderWindow(window, Int32(placement.rawValue), relativeTo: other))
            case .move(let window, let origin):
                try WindowServerError.require(origin.isFinite, .invalidValue(.rect(CGRect(origin: origin, size: .zero))))
                try WindowServerError.check(transaction.moveWindowWithGroup(window, origin))
            case .shape(let window, let bounds): try WindowServerError.check(transaction.setWindowShape(window, try region(bounds)))
            case .cornerRadius(let window, let radius):
                try WindowServerError.require(radius.isFinite && radius >= 0, .invalidValue(.number(radius)))
                try WindowServerError.check(transaction.setWindowCornerRadius(window, radius))
            case .level(let window, let level): try WindowServerError.check(transaction.setWindowLevel(window, level))
            }
        }
        let opacity = operations.reversed().lazy.compactMap { operation in operation[case: \.alpha] }.uniqued(on: \.0).compactMap { window, alpha -> CGError? in
            alpha < 1 && WindowRecord.owner(of: window, on: connection) == connection && isOpaque(window, on: connection) ? SLSConnectionID(connection).setWindowOpacity(window, false) : nil
        }
        let submission = CollectionOfOne(transaction).lazy.map { $0.commit(synchronous: synchronous ? 1 : 0) }
        try chain(opacity, submission).enumerated().forEach { applied, status throws(WindowServerError) in
            try WindowServerError.catching(try WindowServerError.checkSubmission(status)) { (error: WindowServerError) in applied == 0 ? error : error.afterSubmission }
        }
    }

    private static func isOpaque(_ window: CGWindowID, on connection: Int32) -> Bool {
        var opaque = true
        return unsafe SLSConnectionID(connection).getWindowOpacity(window, &opaque) != .success || opaque
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func setAlpha(_ alpha: Float, for window: WindowRecord, synchronous: Bool = false) throws(WindowServerError) {
        try performTransaction([.alpha(currentWindow(matching: window).id, alpha)], synchronous: synchronous)
    }
}
