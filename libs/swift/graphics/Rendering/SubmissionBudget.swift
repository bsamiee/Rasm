internal import Concurrency
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct SubmissionBudget: Equatable, Sendable {
    public let target: TimeInterval
    public let ceiling: Int
    public private(set) var units = 1
    private var cost: TimeInterval?

    public init(ceiling: Int, target: TimeInterval = 0.008) { (self.target, self.ceiling) = (target, max(1, ceiling)) }

    public mutating func record(_ submitted: Int, in seconds: TimeInterval) {
        switch seconds.isFinite && seconds > 0 && submitted > 0 {
        case true:
            let latest = seconds / Double(submitted)
            let expected = max(latest, 0.3 * (cost ?? latest) + 0.7 * latest)
            cost = expected
            let growth = max(units, Int(clamping: 2 * Int128(submitted)))
            let fitting = Int(exactly: max(1, (target / expected).rounded(.down))) ?? ceiling
            units = min(ceiling, growth, fitting)
        case false: ()
        }
    }

    public mutating func spend(on count: Int, _ submit: (Range<Int>) async throws(RenderingError) -> TimeInterval) async throws(RenderingError) {
        var sent = 0
        while let end = try await sendPiece(from: sent, of: count, by: submit) { sent = end }
    }

    private mutating func sendPiece(from start: Int, of count: Int, by submit: (Range<Int>) async throws(RenderingError) -> TimeInterval) async throws(RenderingError) -> Int? {
        let next = start < count ? start..<(start + min(units, count - start)) : nil
        switch next {
        case let piece?:
            try RenderingError.checkCancellation()
            record(piece.count, in: try await submit(piece))
            return piece.upperBound
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FrameRing {
    @discardableResult public func submit(
        units count: Int, within budget: SubmissionBudget, label: String? = nil, encode: (inout PassGraph, Range<Int>) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> SubmissionBudget {
        var budget = budget
        try await budget.spend(on: count) { units throws(RenderingError) in
            let metrics = try await submit(label: label) { graph throws(RenderingError) in try encode(&graph, units) }.completion()
            return metrics.gpuEndTime - metrics.gpuStartTime
        }
        return budget
    }
}
