internal import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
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
    private struct State: Sendable {
        var operations: [WindowTransactionOperation] = []
        var synchronous: Bool
    }

    private let state: Mutex<State>

    init(synchronous: Bool) { state = Mutex(State(synchronous: synchronous)) }

    func stage(_ operations: [WindowTransactionOperation], synchronous: Bool) {
        state.withLock { held in
            held.operations.append(contentsOf: operations)
            held.synchronous = held.synchronous || synchronous
        }
    }

    func snapshot() -> (operations: [WindowTransactionOperation], synchronous: Bool) { state.withLock { held in (held.operations, held.synchronous) } }

    // --- [SUBMISSION]

    static func region(_ bounds: CGRect) throws(WindowServerError) -> CGSRegion {
        var region: Unmanaged<CGSRegion>?
        let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect?(rect, &region) } ?? .notImplemented
        return switch (status, unsafe region?.takeRetainedValue()) {
        case (.success, let created?): created
        case (.success, nil): throw WindowServerError(CGError.failure)
        case (let failed, _): throw WindowServerError(failed)
        }
    }

    static func commit(_ operations: [WindowTransactionOperation], on connection: Int32, synchronous: Bool) throws(WindowServerError) {
        let transaction: SLSTransaction =
            switch unsafe SLSTransactionCreate?(connection)?.takeRetainedValue() {
            case let created?: created
            case nil: throw WindowServerError(CGError.notImplemented)
            }
        let staged = try operations.map { operation throws(WindowServerError) -> Void? in
            switch operation {
            case .alpha(_, let alpha) where !(0...1).contains(alpha): throw .invalidValue(.number(Double(alpha)))
            case .alpha(let window, let alpha): SLSTransactionSetWindowAlpha?(transaction, window, alpha)
            case .transform(let window, let transform, let flags): withUnsafePointer(to: transform) { matrix in unsafe SLSTransactionSetWindowTransform?(transaction, window, 0, flags, matrix) }
            case .order(let window, let other, let placement): SLSTransactionOrderWindow?(transaction, window, Int32(placement.rawValue), other)
            case .move(let window, let origin): SLSTransactionMoveWindowWithGroup?(transaction, window, origin)
            case .shape(let window, let bounds): try SLSTransactionSetWindowShape?(transaction, window, region(bounds))
            case .cornerRadius(let window, let radius): SLSTransactionSetWindowCornerRadius?(transaction, window, radius)
            case .level(let window, let level): SLSTransactionSetWindowLevel?(transaction, window, level)
            }
        }
        switch SLSTransactionCommit {
        case let commit? where !staged.contains(where: { $0 == nil }):
            let translucent = operations.reversed().compactMap { operation -> (window: CGWindowID, alpha: Float)? in
                switch operation {
                case .alpha(let window, let alpha): (window, alpha)
                case .transform, .order, .move, .shape, .cornerRadius, .level: nil
                }
            }.uniqued(on: \.window).filter { entry in
                switch entry.alpha {
                case ..<1 where WindowRecord.owner(of: entry.window, on: connection) == connection:
                    var opaque = true
                    return unsafe SLSGetWindowOpacity?(connection, entry.window, &opaque) != .success || opaque
                default: return false
                }
            }
            let failure = translucent.enumerated().firstNonNil { offset, entry -> (Int, CGError)? in
                switch SLSSetWindowOpacity?(connection, entry.window, false) ?? CGError.notImplemented {
                case .success: nil
                case let status: (offset, status)
                }
            }
            let mode: Int32 =
                switch synchronous {
                case true: 1
                case false: 0
                }
            let (applied, status) = failure ?? (translucent.count, commit(transaction, mode))
            switch (applied, status) {
            case (_, .success): ()
            case (_, .cannotComplete): throw .unansweredMayHaveRun
            case (0, let failure): throw .init(failure)
            case (_, let failure): throw .aggregate([.unansweredMayHaveRun, .init(failure)])
            }
        default: throw WindowServerError(CGError.notImplemented)
        }
    }
}
