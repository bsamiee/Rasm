internal import Algorithms
internal import Concurrency
public import Foundation
public import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct SubmissionBudget: Sendable {
    public let pace: scheduling_pace
    public let ceiling: Int
    private var cost = scheduling_cost()

    public init(ceiling: Int, pace: scheduling_pace = scheduling_pace_shared) { (self.pace, self.ceiling) = (scheduling_pace_resolve(pace), max(1, ceiling)) }

    public var units: Int { max(1, (1..<(ceiling + 1)).partitioningIndex { units in scheduling_cost_permits(cost, Double(units), Double(pace.command)) == 0 } - 1) }

    public mutating func record(_ submitted: Int, in seconds: TimeInterval) {
        cost = seconds.isFinite && seconds > 0 && submitted > 0 ? scheduling_cost_observe(cost, Double(submitted), seconds) : cost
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
        let pace = budget.pace
        try await budget.spend(on: count) { units throws(RenderingError) in
            try await submit(label: label, pace: pace) { graph throws(RenderingError) in try encode(&graph, units) }.completion().gpuTime
        }
        return budget
    }
}
