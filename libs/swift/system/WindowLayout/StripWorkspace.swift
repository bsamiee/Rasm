public import CoreGraphics
import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripColumnStyle: String, Hashable, Codable, Sendable {
    case normal
    case tabbed
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable
@TaggedDecodable
public enum ProportionalSize: Hashable, Sendable {
    // --- [CASES]

    case fraction(ratio: Double)
    case points(value: Double)
    case fillRemaining

    // --- [RESOLUTION]

    public func resolved(available: Double) -> Double? {
        switch self {
            case .fraction(let ratio): max(1, available * min(max(0.05, ratio), 2.0))
            case .points(let pts): max(1, pts)
            case .fillRemaining: nil
        }
    }
}

@TaggedEncodable
@TaggedDecodable
public enum OffsetTransition: Hashable, Sendable {
    case jump(target: Double)
    case spring(target: Double, initialVelocity: Double)
    case deceleration(velocity: Double)
    case edgeScroll(target: Double)

    public func rebased(by delta: Double) -> Self {
        switch self {
            case .jump(let target): .jump(target: target + delta)
            case .spring(let target, let velocity): .spring(target: target + delta, initialVelocity: velocity)
            case .deceleration(let velocity): .deceleration(velocity: velocity)
            case .edgeScroll(let target): .edgeScroll(target: target + delta)
        }
    }
}

public struct ViewportState: Hashable, Codable, Sendable {
    public let activeColumnIndex: Int
    public let viewOffset: Double
    public let transition: OffsetTransition?

    public init(activeColumnIndex: Int = 0, viewOffset: Double = 0, transition: OffsetTransition? = nil) {
        self.activeColumnIndex = activeColumnIndex
        self.viewOffset = viewOffset
        self.transition = transition
    }

    public func rebased(by delta: Double) -> Self {
        Self(activeColumnIndex: activeColumnIndex, viewOffset: viewOffset + delta, transition: transition?.rebased(by: delta))
    }
}

public struct AxisSolveRequest: Hashable, Sendable {
    public let preferred: Double?
    public let min: Double
    public let max: Double
    public let weight: Double

    public init(preferred: Double? = nil, min: Double = 100, max: Double = .infinity, weight: Double = 1) {
        self.preferred = preferred
        self.min = min
        self.max = max
        self.weight = Swift.max(0.01, weight)
    }
}

public struct AxisSolveMemo: Hashable, Sendable {
    public let revision: UInt64
    public let availableSpace: Double
    public let gap: Double
    public let spans: [Double]

    public init(revision: UInt64, availableSpace: Double, gap: Double, spans: [Double]) {
        self.revision = revision
        self.availableSpace = availableSpace
        self.gap = gap
        self.spans = spans
    }
}

public struct StripColumn<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: UUID
    public let style: StripColumnStyle
    public let widthPolicy: ProportionalSize
    public let members: [WindowID]
    public let heights: [ProportionalSize]
    public let activeMemberIndex: Int

    public init(
        members: [WindowID],
        id: UUID = UUID(),
        style: StripColumnStyle = .normal,
        widthPolicy: ProportionalSize = .fraction(ratio: 0.5),
        heights: [ProportionalSize]? = nil,
        activeMemberIndex: Int = 0,
    ) {
        self.id = id
        self.style = style
        self.widthPolicy = widthPolicy
        self.members = members
        self.heights = heights ?? Array(repeating: .fillRemaining, count: members.count)
        self.activeMemberIndex = min(max(0, activeMemberIndex), max(0, members.count - 1))
    }
}

extension StripColumn: Codable where WindowID: Codable {}

public struct GestureSnapPlan: Hashable, Codable, Sendable {
    public let targetColumnIndex: Int
    public let targetOffset: Double

    public init(targetColumnIndex: Int, targetOffset: Double) {
        self.targetColumnIndex = targetColumnIndex
        self.targetOffset = targetOffset
    }
}

public struct GestureMomentumPlan: Hashable, Codable, Sendable {
    public let predictedOffset: Double
    public let snap: GestureSnapPlan

    public init(predictedOffset: Double, snap: GestureSnapPlan) {
        self.predictedOffset = predictedOffset
        self.snap = snap
    }
}

public struct StripWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public let columns: [StripColumn<WindowID>]
    public let viewport: ViewportState
    public let axisSolveRevision: UInt64

    public init(columns: [StripColumn<WindowID>] = [], viewport: ViewportState = ViewportState(), axisSolveRevision: UInt64 = 0) {
        self.columns = columns
        self.viewport = viewport
        self.axisSolveRevision = axisSolveRevision
    }

    // --- [LAYOUT]

    public func columnWidths(viewportWidth: Double, gap: Double) -> [Double] {
        guard !columns.isEmpty else { return [] }
        return columns.map { column in
            switch column.widthPolicy {
                case .fraction(let ratio): max(100, (viewportWidth - gap) * min(max(0.1, ratio), 1.0))
                case .points(let pts): max(100, pts)
                case .fillRemaining: max(100, viewportWidth)
            }
        }
    }

    public func resolveLayout(in bounds: CGRect, gap: Double = 8, columnGap: Double = 8) -> [WindowID: CGRect] {
        guard !columns.isEmpty, bounds.width > 0, bounds.height > 0 else { return [:] }
        let widths = columnWidths(viewportWidth: bounds.width, gap: columnGap)
        let columnOrigins = DisplayFrame.cumulativeOffsets(for: widths, start: bounds.minX - viewport.viewOffset, gap: columnGap)
        let pairs = zip(columnOrigins, zip(widths, columns)).flatMap { colX, widthAndCol -> [(WindowID, CGRect)] in
            let (colW, column) = widthAndCol
            guard !column.members.isEmpty else { return [] }
            let requests = column.members.indices.map { idx in
                let policy = column.heights.indices.contains(idx) ? column.heights[idx] : .fillRemaining
                return AxisSolveRequest(preferred: policy.resolved(available: bounds.height), min: 60, max: bounds.height, weight: 1)
            }
            let heights = StripAxisSolver.solve(requests, availableSpace: bounds.height, gap: gap, isTabbed: column.style == .tabbed)
            let yOrigins =
                column.style == .tabbed
                ? Array(repeating: bounds.minY, count: column.members.count)
                : DisplayFrame.cumulativeOffsets(for: heights, start: bounds.minY, gap: gap)
            return zip(column.members, zip(yOrigins, heights)).map { memberID, yAndH in
                (memberID, CGRect(x: colX, y: yAndH.0, width: colW, height: yAndH.1))
            }
        }
        return Dictionary(pairs) { _, rhs in rhs }
    }

    public func snapPlan(for offset: Double, viewportWidth: Double, gap: Double) -> GestureSnapPlan {
        guard !columns.isEmpty else { return GestureSnapPlan(targetColumnIndex: 0, targetOffset: 0) }
        let widths = columnWidths(viewportWidth: viewportWidth, gap: gap)
        let offsets = DisplayFrame.cumulativeOffsets(for: widths, gap: gap)
        let best = offsets.enumerated().min { lhs, rhs in abs(lhs.element - offset) < abs(rhs.element - offset) }
        return GestureSnapPlan(targetColumnIndex: best?.offset ?? 0, targetOffset: best?.element ?? 0)
    }

    public func momentumPlan(velocity: Double, viewportWidth: Double, gap: Double, decelerationRate: Double = 0.998) -> GestureMomentumPlan {
        let curve = DecelerationCurve(initialValue: viewport.viewOffset, initialVelocity: velocity, decelerationRate: decelerationRate)
        let predicted = curve.restingValue
        return GestureMomentumPlan(predictedOffset: predicted, snap: snapPlan(for: predicted, viewportWidth: viewportWidth, gap: gap))
    }

    // --- [TRANSITIONS]

    public func focusingColumn(_ index: Int, viewportWidth: Double, gap: Double, centerActive: Bool = false) -> Self {
        guard columns.indices.contains(index) else { return self }
        let widths = columnWidths(viewportWidth: viewportWidth, gap: gap)
        let colStart = (0..<index).reduce(0.0) { sum, idx in sum + widths[idx] + gap }
        let colWidth = widths[index]
        let targetOffset: Double =
            switch (centerActive, colStart) {
                case (true, _): max(0, colStart - max(0, (viewportWidth - colWidth) / 2))
                case (false, let start) where start < viewport.viewOffset: start
                case (false, let start) where start + colWidth > viewport.viewOffset + viewportWidth: max(0, start + colWidth - viewportWidth)
                case (false, _): viewport.viewOffset
            }
        return Self(
            columns: columns,
            viewport: ViewportState(activeColumnIndex: index, viewOffset: targetOffset, transition: .spring(target: targetOffset, initialVelocity: 0)),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func centeringActiveColumn(viewportWidth: Double, gap: Double) -> Self {
        focusingColumn(viewport.activeColumnIndex, viewportWidth: viewportWidth, gap: gap, centerActive: true)
    }

    public func insertingColumn(_ column: StripColumn<WindowID>, at index: Int? = nil) -> Self {
        var next = columns
        let targetIndex = min(max(0, index ?? (columns.isEmpty ? 0 : viewport.activeColumnIndex + 1)), next.count)
        next.insert(column, at: targetIndex)
        return Self(
            columns: next,
            viewport: ViewportState(activeColumnIndex: targetIndex, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func removingWindow(_ id: WindowID) -> Self {
        let nextColumns = columns.compactMap { column -> StripColumn<WindowID>? in
            let remaining = column.members.filter { member in member != id }
            guard !remaining.isEmpty else { return nil }
            let remainingHeights = zip(column.members, column.heights).compactMap { member, height in member == id ? nil : height }
            return StripColumn(
                members: remaining,
                id: column.id,
                style: column.style,
                widthPolicy: column.widthPolicy,
                heights: remainingHeights,
                activeMemberIndex: min(column.activeMemberIndex, remaining.count - 1),
            )
        }
        let nextActive = min(viewport.activeColumnIndex, max(0, nextColumns.count - 1))
        return Self(
            columns: nextColumns,
            viewport: ViewportState(activeColumnIndex: nextActive, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func movingActiveColumn(by offset: Int) -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current), offset != 0 else { return self }
        let target = min(max(0, current + offset), columns.count - 1)
        guard target != current else { return self }
        var next = columns
        let moved = next.remove(at: current)
        next.insert(moved, at: target)
        return Self(
            columns: next,
            viewport: ViewportState(activeColumnIndex: target, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func resizingActiveColumn(to widthPolicy: ProportionalSize) -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current) else { return self }
        var next = columns
        let existing = next[current]
        next[current] = StripColumn(
            members: existing.members,
            id: existing.id,
            style: existing.style,
            widthPolicy: widthPolicy,
            heights: existing.heights,
            activeMemberIndex: existing.activeMemberIndex,
        )
        return Self(columns: next, viewport: viewport, axisSolveRevision: axisSolveRevision + 1)
    }

    public func togglingActiveColumnTabbed() -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current) else { return self }
        var next = columns
        let existing = next[current]
        next[current] = StripColumn(
            members: existing.members,
            id: existing.id,
            style: existing.style == .tabbed ? .normal : .tabbed,
            widthPolicy: existing.widthPolicy,
            heights: existing.heights,
            activeMemberIndex: existing.activeMemberIndex,
        )
        return Self(columns: next, viewport: viewport, axisSolveRevision: axisSolveRevision + 1)
    }

    public func consumingNeighbor(direction: DisplayDirection) -> Self {
        let delta: Int? =
            switch direction {
                case .left: -1
                case .right: 1
                case .up, .down: nil
            }
        let current = viewport.activeColumnIndex
        guard let delta, columns.indices.contains(current) else { return self }
        let neighborIdx = current + delta
        guard columns.indices.contains(neighborIdx), !columns[neighborIdx].members.isEmpty else { return self }
        let donor = columns[neighborIdx]
        let movedIndex = donor.activeMemberIndex
        let movedMember = donor.members[movedIndex]
        let movedHeight = donor.heights.indices.contains(movedIndex) ? donor.heights[movedIndex] : .fillRemaining

        var next = columns
        let target = next[current]
        next[current] = StripColumn(
            members: target.members + [movedMember],
            id: target.id,
            style: target.style,
            widthPolicy: target.widthPolicy,
            heights: target.heights + [movedHeight],
            activeMemberIndex: target.members.count,
        )
        var donorMembers = donor.members
        donorMembers.remove(at: movedIndex)
        var donorHeights = donor.heights
        if donorHeights.indices.contains(movedIndex) { donorHeights.remove(at: movedIndex) }
        var nextActive = current
        if donorMembers.isEmpty {
            next.remove(at: neighborIdx)
            if neighborIdx < current { nextActive -= 1 }
        } else {
            next[neighborIdx] = StripColumn(
                members: donorMembers,
                id: donor.id,
                style: donor.style,
                widthPolicy: donor.widthPolicy,
                heights: donorHeights,
                activeMemberIndex: min(movedIndex, donorMembers.count - 1),
            )
        }
        return Self(
            columns: next,
            viewport: ViewportState(activeColumnIndex: nextActive, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func expellingActiveMember() -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current), columns[current].members.count > 1 else { return self }
        let existing = columns[current]
        let memberIdx = existing.activeMemberIndex
        let expelledID = existing.members[memberIdx]
        let expelledHeight = existing.heights.indices.contains(memberIdx) ? existing.heights[memberIdx] : .fillRemaining
        var remainingMembers = existing.members
        remainingMembers.remove(at: memberIdx)
        var remainingHeights = existing.heights
        if remainingHeights.indices.contains(memberIdx) { remainingHeights.remove(at: memberIdx) }
        var next = columns
        next[current] = StripColumn(
            members: remainingMembers,
            id: existing.id,
            style: existing.style,
            widthPolicy: existing.widthPolicy,
            heights: remainingHeights,
            activeMemberIndex: min(memberIdx, remainingMembers.count - 1),
        )
        let newColumn = StripColumn(members: [expelledID], widthPolicy: existing.widthPolicy, heights: [expelledHeight])
        next.insert(newColumn, at: current + 1)
        return Self(
            columns: next,
            viewport: ViewportState(activeColumnIndex: current + 1, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }
}

extension StripWorkspace: Codable where WindowID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StripAxisSolver: Sendable {
    public static func solve(
        _ requests: [AxisSolveRequest],
        availableSpace: Double,
        gap: Double,
        isTabbed: Bool,
    ) -> [Double] {
        guard !requests.isEmpty else { return [] }
        if isTabbed {
            return Array(repeating: max(1, availableSpace), count: requests.count)
        }
        let usable = max(0, availableSpace - gap * Double(max(0, requests.count - 1)))
        let initial = requests.map { request -> (span: Double, locked: Bool, request: AxisSolveRequest) in
            if let preferred = request.preferred {
                let clamped = min(request.max, max(request.min, preferred))
                return (clamped, true, request)
            }
            return (request.min, false, request)
        }
        let fixedSum = initial.filter(\.locked).reduce(0) { sum, entry in sum + entry.span }
        let unlocked = initial.enumerated().filter { _, entry in !entry.locked }
        guard !unlocked.isEmpty else {
            return rescaleToFit(spans: initial.map(\.span), mins: requests.map(\.min), available: usable)
        }
        let remaining = max(0, usable - fixedSum)
        let distributed = waterFill(
            remaining: remaining,
            entries: unlocked.map { idx, entry in (idx: idx, min: entry.request.min, max: entry.request.max, weight: entry.request.weight) },
            settled: Dictionary(uniqueKeysWithValues: initial.enumerated().map { idx, entry in (idx, entry.span) }),
        )
        return requests.indices.map { idx in distributed[idx] ?? requests[idx].min }
    }

    public static func packedSecondarySpans(
        weights: [Double],
        mins: [Double],
        maxes: [Double],
        availableSpace: Double,
        gap: Double,
    ) -> [Double] {
        let requests = weights.indices.map { idx in
            AxisSolveRequest(
                preferred: nil,
                min: mins.indices.contains(idx) ? mins[idx] : 60,
                max: maxes.indices.contains(idx) ? maxes[idx] : .infinity,
                weight: weights[idx],
            )
        }
        return solve(requests, availableSpace: availableSpace, gap: gap, isTabbed: false)
    }

    public static func columnFillingSpans(
        preferred: [Double?],
        availableSpace: Double,
        gap: Double,
    ) -> [Double] {
        let requests = preferred.map { value in AxisSolveRequest(preferred: value, min: 60, max: availableSpace, weight: 1) }
        return solve(requests, availableSpace: availableSpace, gap: gap, isTabbed: false)
    }

    // --- [WATER_FILL]

    private static func waterFill(
        remaining: Double,
        entries: [(idx: Int, min: Double, max: Double, weight: Double)],
        settled: [Int: Double],
    ) -> [Int: Double] {
        guard !entries.isEmpty else { return settled }
        let totalWeight = entries.reduce(0) { sum, entry in sum + entry.weight }
        guard totalWeight > 0 else { return settled }
        let proposed = entries.map { entry -> (entry: (idx: Int, min: Double, max: Double, weight: Double), span: Double, clamped: Bool) in
            let share = remaining * (entry.weight / totalWeight)
            let span = min(entry.max, max(entry.min, share))
            return (entry, span, span <= entry.min + 1e-6 || span >= entry.max - 1e-6)
        }
        let newlyClamped = proposed.filter(\.clamped)
        if newlyClamped.isEmpty || newlyClamped.count == entries.count {
            return settled.merging(proposed.map { item in (item.entry.idx, item.span) }) { _, rhs in rhs }
        }
        let nextSettled = settled.merging(newlyClamped.map { item in (item.entry.idx, item.span) }) { _, rhs in rhs }
        let consumed = newlyClamped.reduce(0) { sum, item in sum + item.span }
        let nextEntries = proposed.filter { item in !item.clamped }.map(\.entry)
        return waterFill(remaining: max(0, remaining - consumed), entries: nextEntries, settled: nextSettled)
    }

    private static func rescaleToFit(spans: [Double], mins: [Double], available: Double) -> [Double] {
        let total = spans.reduce(0, +)
        guard total > available + 0.5, total > 0 else { return spans }
        let scale = available / total
        return zip(spans, mins).map { span, minVal in max(minVal, span * scale) }
    }
}

public enum HiddenWindowPlacementResolver: Sendable {
    public static func resolve(
        offscreenEdge: CGRectEdge,
        windowSize: CGSize,
        displayFrame: CGRect,
        otherDisplayFrames: [CGRect] = [],
        peekSize: Double = 1,
    ) -> CGRect {
        let clampedPeek = max(1, peekSize)
        let candidateEdges: [CGRectEdge] = [offscreenEdge, .minXEdge, .maxXEdge, .minYEdge, .maxYEdge]
        let candidates = candidateEdges.map { edge -> CGRect in
            switch edge {
                case .minXEdge:
                    CGRect(x: displayFrame.minX - windowSize.width + clampedPeek, y: displayFrame.midY - windowSize.height / 2, width: windowSize.width, height: windowSize.height)
                case .maxXEdge:
                    CGRect(x: displayFrame.maxX - clampedPeek, y: displayFrame.midY - windowSize.height / 2, width: windowSize.width, height: windowSize.height)
                case .minYEdge:
                    CGRect(x: displayFrame.midX - windowSize.width / 2, y: displayFrame.minY - windowSize.height + clampedPeek, width: windowSize.width, height: windowSize.height)
                case .maxYEdge:
                    CGRect(x: displayFrame.midX - windowSize.width / 2, y: displayFrame.maxY - clampedPeek, width: windowSize.width, height: windowSize.height)
            }
        }
        return candidates.min { lhs, rhs in
            overlapArea(lhs, against: otherDisplayFrames) < overlapArea(rhs, against: otherDisplayFrames)
        } ?? candidates[0]
    }

    private static func overlapArea(_ rect: CGRect, against displays: [CGRect]) -> Double {
        displays.reduce(0) { total, display in
            let overlap = rect.intersection(display)
            return total + (overlap.isNull ? 0 : Double(overlap.width * overlap.height))
        }
    }
}
