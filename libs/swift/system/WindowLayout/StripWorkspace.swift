public import CoreGraphics
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripColumnStyle: String, Hashable, Codable, Sendable {
    case normal
    case tabbed
}

public enum ColumnAlignment: String, Hashable, Codable, Sendable {
    case leading
    case center
    case onOverflow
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

public struct StripLayoutPolicy: Hashable, Codable, Sendable {
    public let minimumColumnWidth: Double
    public let minimumMemberHeight: Double

    public static let standard = Self()

    public init(minimumColumnWidth: Double = 100, minimumMemberHeight: Double = 60) {
        self.minimumColumnWidth = max(0, minimumColumnWidth)
        self.minimumMemberHeight = max(0, minimumMemberHeight)
    }
}

public struct AxisSolveRequest: Hashable, Sendable {
    public let preferred: Double?
    public let min: Double
    public let max: Double
    public let weight: Double

    public init(preferred: Double? = nil, min: Double = 100, max: Double = .infinity, weight: Double = 1) {
        self.preferred = preferred.flatMap { value in value.isFinite ? value : nil }
        self.min = min.isFinite ? Swift.max(0, min) : 0
        self.max = max.isNaN ? .infinity : Swift.max(self.min, max)
        self.weight = weight.isFinite ? Swift.max(Double.leastNormalMagnitude, weight) : 1
    }
}

public struct AxisSolveMemo: Hashable, Sendable {
    public let revision: UInt64
    public let availableSpace: Double
    public let gap: Double
    public let spans: [Double]
    private let requests: [AxisSolveRequest]?
    private let style: StripColumnStyle?

    public init(revision: UInt64, availableSpace: Double, gap: Double, spans: [Double]) {
        self.revision = revision
        self.availableSpace = availableSpace
        self.gap = gap
        self.spans = spans
        requests = nil
        style = nil
    }

    fileprivate init(
        revision: UInt64,
        availableSpace: Double,
        gap: Double,
        requests: [AxisSolveRequest],
        style: StripColumnStyle,
    ) {
        self.revision = revision
        self.availableSpace = availableSpace
        self.gap = gap
        self.requests = requests
        self.style = style
        spans = StripAxisSolver.solve(requests, availableSpace: availableSpace, gap: gap, isTabbed: style == .tabbed)
    }

    fileprivate func matches(revision: UInt64, availableSpace: Double, gap: Double, requests: [AxisSolveRequest], style: StripColumnStyle) -> Bool {
        self.revision == revision && self.availableSpace == availableSpace && self.gap == gap
            && self.requests == requests && self.style == style
    }
}

public struct StripColumn<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: UUID
    public fileprivate(set) var style: StripColumnStyle
    public fileprivate(set) var widthPolicy: ProportionalSize
    public fileprivate(set) var members: [WindowID]
    public fileprivate(set) var heights: [ProportionalSize]
    public fileprivate(set) var activeMemberIndex: Int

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
        self.heights = members.indices.map { index in
            heights.flatMap { values in values.indices.contains(index) ? values[index] : nil } ?? .fillRemaining
        }
        self.activeMemberIndex = min(max(0, activeMemberIndex), max(0, members.count - 1))
    }

    fileprivate consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    fileprivate func removingMembers(at indices: Set<Int>) -> Self {
        let remaining = members.indices.filter { !indices.contains($0) }
        let active =
            remaining.firstIndex(of: activeMemberIndex)
            ?? min(remaining.count { $0 < activeMemberIndex }, max(0, remaining.count - 1))
        return Self(
            members: remaining.map { members[$0] },
            id: id,
            style: style,
            widthPolicy: widthPolicy,
            heights: remaining.map { heightPolicy(at: $0) },
            activeMemberIndex: active,
        )
    }

    fileprivate func heightPolicy(at index: Int) -> ProportionalSize {
        heights.indices.contains(index) ? heights[index] : .fillRemaining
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

    public func columnWidths(viewportWidth: Double, gap: Double, policy: StripLayoutPolicy = .standard) -> [Double] {
        columns.map { column in
            switch column.widthPolicy {
                case .fraction(let ratio): max(policy.minimumColumnWidth, (viewportWidth - gap) * min(max(0.1, ratio), 1.0))
                case .points(let pts): max(policy.minimumColumnWidth, pts)
                case .fillRemaining: max(policy.minimumColumnWidth, viewportWidth)
            }
        }
    }

    public func resolveLayout(
        in bounds: CGRect,
        gap: Double = 8,
        columnGap: Double = 8,
        policy: StripLayoutPolicy = .standard,
    ) -> [WindowID: CGRect] {
        resolveLayout(in: bounds, reusing: [:], gap: gap, columnGap: columnGap, policy: policy).frames
    }

    public func resolveLayout(
        in bounds: CGRect,
        reusing memo: [UUID: AxisSolveMemo],
        gap: Double = 8,
        columnGap: Double = 8,
        policy: StripLayoutPolicy = .standard,
    ) -> (frames: [WindowID: CGRect], memo: [UUID: AxisSolveMemo]) {
        guard !columns.isEmpty, bounds.width > 0, bounds.height > 0 else { return ([:], [:]) }
        let gap = max(0, gap)
        let columnGap = max(0, columnGap)
        let widths = columnWidths(viewportWidth: bounds.width, gap: columnGap, policy: policy)
        let columnOrigins = DisplayFrame.cumulativeOffsets(for: widths, start: bounds.minX - viewport.viewOffset, gap: columnGap)
        let resolved = columns.indices.map { index -> (id: UUID, memo: AxisSolveMemo, frames: [(WindowID, CGRect)]) in
            let column = columns[index]
            let requests = column.members.indices.map { memberIndex in
                let height = column.heightPolicy(at: memberIndex)
                return AxisSolveRequest(preferred: height.resolved(available: bounds.height), min: policy.minimumMemberHeight, max: bounds.height)
            }
            let cached = memo[column.id].flatMap { entry in
                entry.matches(revision: axisSolveRevision, availableSpace: bounds.height, gap: gap, requests: requests, style: column.style) ? entry : nil
            }
            let solution =
                cached
                ?? AxisSolveMemo(
                    revision: axisSolveRevision,
                    availableSpace: bounds.height,
                    gap: gap,
                    requests: requests,
                    style: column.style,
                )
            let yOrigins: [Double] =
                switch column.style {
                    case .tabbed: Array(repeating: Double(bounds.minY), count: column.members.count)
                    case .normal: DisplayFrame.cumulativeOffsets(for: solution.spans, start: bounds.minY, gap: gap)
                }
            let frames = column.members.indices.map { memberIndex in
                (column.members[memberIndex], CGRect(x: columnOrigins[index], y: yOrigins[memberIndex], width: widths[index], height: solution.spans[memberIndex]))
            }
            return (column.id, solution, frames)
        }
        return (
            Dictionary(resolved.flatMap(\.frames)) { _, rhs in rhs },
            Dictionary(resolved.map { entry in (entry.id, entry.memo) }) { _, rhs in rhs },
        )
    }

    public func snapPlan(for offset: Double, viewportWidth: Double, gap: Double) -> GestureSnapPlan {
        guard !columns.isEmpty else { return GestureSnapPlan(targetColumnIndex: 0, targetOffset: 0) }
        let widths = columnWidths(viewportWidth: viewportWidth, gap: gap)
        let offsets = DisplayFrame.cumulativeOffsets(for: widths, gap: gap)
        let best = offsets.enumerated().min { lhs, rhs in abs(lhs.element - offset) < abs(rhs.element - offset) }
        return GestureSnapPlan(targetColumnIndex: best?.offset ?? 0, targetOffset: best?.element ?? 0)
    }

    public func momentumPlan(velocity: Double, viewportWidth: Double, gap: Double, decelerationRate: Double = StripDynamicsPolicy.standard.decelerationRate) -> GestureMomentumPlan {
        let curve = DecelerationCurve(initialValue: viewport.viewOffset, initialVelocity: velocity, decelerationRate: decelerationRate)
        let predicted = curve.restingValue
        return GestureMomentumPlan(predictedOffset: predicted, snap: snapPlan(for: predicted, viewportWidth: viewportWidth, gap: gap))
    }

    // --- [TRANSITIONS]

    public func focusingColumn(_ index: Int, viewportWidth: Double, gap: Double, centerActive: Bool = false) -> Self {
        focusingColumn(index, viewportWidth: viewportWidth, gap: gap, alignment: centerActive ? .center : .onOverflow)
    }

    public func focusingColumn(
        _ index: Int,
        viewportWidth: Double,
        gap: Double,
        alignment: ColumnAlignment,
        policy: StripLayoutPolicy = .standard,
    ) -> Self {
        guard columns.indices.contains(index) else { return self }
        let widths = columnWidths(viewportWidth: viewportWidth, gap: gap, policy: policy)
        let start = DisplayFrame.cumulativeOffsets(for: widths, gap: gap)[index]
        let width = widths[index]
        let target =
            switch alignment {
                case .leading: start
                case .center: max(0, start - max(0, (viewportWidth - width) / 2))
                case .onOverflow: min(start, max(viewport.viewOffset, start + width - viewportWidth))
            }
        return Self(
            columns: columns,
            viewport: ViewportState(activeColumnIndex: index, viewOffset: target, transition: .spring(target: target, initialVelocity: 0)),
            axisSolveRevision: axisSolveRevision,
        )
    }

    public func centeringActiveColumn(viewportWidth: Double, gap: Double) -> Self {
        focusingColumn(viewport.activeColumnIndex, viewportWidth: viewportWidth, gap: gap, alignment: .center)
    }

    public func focusingMember(direction: DisplayDirection) -> Self {
        let index = viewport.activeColumnIndex
        guard columns.indices.contains(index) else { return self }
        let column = columns[index]
        let nextIndex =
            switch direction {
                case .up: max(0, column.activeMemberIndex - 1)
                case .down: min(max(0, column.members.count - 1), column.activeMemberIndex + 1)
                case .left, .right: column.activeMemberIndex
            }
        guard nextIndex != column.activeMemberIndex else { return self }
        let updated = column.with { entry in entry.activeMemberIndex = nextIndex }
        let nextColumns = columns.enumerated().map { offset, entry in offset == index ? updated : entry }
        return Self(columns: nextColumns, viewport: viewport, axisSolveRevision: axisSolveRevision)
    }

    public func cyclingColumnWidth(presets: [ProportionalSize]) -> Self {
        guard columns.indices.contains(viewport.activeColumnIndex), let first = presets.first else { return self }
        let current = columns[viewport.activeColumnIndex].widthPolicy
        let next = presets.firstIndex(of: current).map { presets[($0 + 1) % presets.count] } ?? first
        return next == current ? self : resizingActiveColumn(to: next)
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
        guard columns.contains(where: { column in column.members.contains(id) }) else { return self }
        let nextColumns = columns.compactMap { column -> StripColumn<WindowID>? in
            let indices = Set(column.members.indices.filter { column.members[$0] == id })
            let remaining = column.removingMembers(at: indices)
            return remaining.members.isEmpty ? nil : remaining
        }
        let activeID = columns.indices.contains(viewport.activeColumnIndex) ? columns[viewport.activeColumnIndex].id : nil
        let nextActive = nextColumns.firstIndex { column in column.id == activeID } ?? min(viewport.activeColumnIndex, max(0, nextColumns.count - 1))
        return Self(
            columns: nextColumns,
            viewport: ViewportState(activeColumnIndex: nextActive, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func movingActiveColumn(by offset: Int) -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current), offset != 0 else { return self }
        let target = current + min(max(-current, offset), columns.count - 1 - current)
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
        editingActiveColumn { column in column.widthPolicy = widthPolicy }
    }

    public func togglingActiveColumnTabbed() -> Self {
        editingActiveColumn { column in column.style = column.style == .tabbed ? .normal : .tabbed }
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
        let neighborIndex = current + delta
        guard columns.indices.contains(neighborIndex) else { return self }
        let donor = columns[neighborIndex]
        let movedIndex = donor.activeMemberIndex
        guard donor.members.indices.contains(movedIndex) else { return self }

        let remaining = donor.removingMembers(at: [movedIndex])
        let receiving = columns[current].with { column in
            column.activeMemberIndex = column.members.count
            column.heights = column.members.indices.map { column.heightPolicy(at: $0) } + [donor.heightPolicy(at: movedIndex)]
            column.members.append(donor.members[movedIndex])
        }
        let nextColumns: [StripColumn<WindowID>] = columns.enumerated().compactMap { index, column in
            switch index {
                case current: receiving
                case neighborIndex: remaining.members.isEmpty ? nil : remaining
                default: column
            }
        }
        let nextIndex = remaining.members.isEmpty && neighborIndex < current ? current - 1 : current
        return Self(
            columns: nextColumns,
            viewport: ViewportState(activeColumnIndex: nextIndex, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    public func expellingActiveMember() -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current) else { return self }
        let column = columns[current]
        let memberIndex = column.activeMemberIndex
        guard column.members.count > 1, column.members.indices.contains(memberIndex) else { return self }
        let remaining = column.removingMembers(at: [memberIndex])
        let expelled = StripColumn(
            members: [column.members[memberIndex]],
            widthPolicy: column.widthPolicy,
            heights: [column.heightPolicy(at: memberIndex)],
        )
        let nextColumns = columns.enumerated().flatMap { index, entry in index == current ? [remaining, expelled] : [entry] }
        return Self(
            columns: nextColumns,
            viewport: ViewportState(activeColumnIndex: current + 1, viewOffset: viewport.viewOffset, transition: viewport.transition),
            axisSolveRevision: axisSolveRevision + 1,
        )
    }

    private func editingActiveColumn(_ edit: (inout StripColumn<WindowID>) -> Void) -> Self {
        let current = viewport.activeColumnIndex
        guard columns.indices.contains(current) else { return self }
        let updated = columns[current].with(edit)
        guard columns[current] != updated else { return self }
        let nextColumns = columns.enumerated().map { index, column in index == current ? updated : column }
        return Self(columns: nextColumns, viewport: viewport, axisSolveRevision: axisSolveRevision + 1)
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
        guard !isTabbed else { return Array(repeating: max(1, availableSpace), count: requests.count) }
        let usable = max(0, availableSpace - max(0, gap) * Double(requests.count - 1))
        let preferredSpans = requests.map { request in request.preferred.map { min(request.max, max(request.min, $0)) } }
        let minimumSum = requests.map(\.min).reduce(0, +)
        let baseline = zip(requests, preferredSpans).map { request, preferred in preferred ?? request.min }
        guard usable > minimumSum else { return requests.map(\.min) }
        guard baseline.reduce(0, +) <= usable else {
            let compressed = zip(requests, baseline).map { request, span in
                AxisSolveRequest(min: request.min, max: span, weight: span)
            }
            return waterFill(compressed, available: usable)
        }
        let flexible = requests.indices.filter { preferredSpans[$0] == nil }
        let remaining = usable - preferredSpans.compactMap(\.self).reduce(0, +)
        let distributed = waterFill(flexible.map { requests[$0] }, available: remaining)
        let spans = Dictionary(uniqueKeysWithValues: zip(flexible, distributed))
        return requests.indices.map { preferredSpans[$0] ?? spans[$0] ?? requests[$0].min }
    }

    public static func packedSecondarySpans(
        weights: [Double],
        mins: [Double],
        maxes: [Double],
        availableSpace: Double,
        gap: Double,
        policy: StripLayoutPolicy = .standard,
    ) -> [Double] {
        let requests = weights.indices.map { idx in
            AxisSolveRequest(
                preferred: nil,
                min: mins.indices.contains(idx) ? mins[idx] : policy.minimumMemberHeight,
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
        policy: StripLayoutPolicy = .standard,
    ) -> [Double] {
        let requests = preferred.map { value in AxisSolveRequest(preferred: value, min: policy.minimumMemberHeight, max: availableSpace) }
        return solve(requests, availableSpace: availableSpace, gap: gap, isTabbed: false)
    }

    // --- [WATER_FILL]

    private static func waterFill(_ requests: [AxisSolveRequest], available: Double) -> [Double] {
        guard !requests.isEmpty else { return [] }
        let seed = (
            remaining: available,
            active: Array(requests.indices),
            allocated: [Int: Double](),
        )
        let steps = sequence(first: seed) { state in
            guard !state.active.isEmpty else { return nil }
            let largestWeight = state.active.map { index in requests[index].weight }.max() ?? 1
            let totalWeight = state.active.map { index in requests[index].weight / largestWeight }.reduce(0, +)
            let proposed = state.active.map { index in
                let request = requests[index]
                let share = state.remaining * (request.weight / largestWeight / totalWeight)
                let span = min(request.max, max(request.min, share))
                return (index: index, share: share, span: span)
            }
            let residual = state.remaining - proposed.map(\.span).reduce(0, +)
            let clamped = proposed.filter { item in
                switch residual {
                    case ..<0: item.span > item.share
                    case 0: true
                    default: item.span < item.share
                }
            }
            let fixed = clamped.isEmpty ? proposed : clamped
            let allocated = state.allocated.merging(fixed.map { item in (item.index, item.span) }) { _, rhs in rhs }
            let active = state.active.filter { allocated[$0] == nil }
            let remaining = max(0, state.remaining - fixed.map(\.span).reduce(0, +))
            return (remaining, active, allocated)
        }
        let solution = steps.reduce(seed) { _, step in step }
        return requests.indices.map { solution.allocated[$0] ?? requests[$0].min }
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
