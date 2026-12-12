internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import Errors
public import Foundation
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripColumnStyle: Sendable { case normal, tabbed }

public enum ColumnAlignment: Sendable { case leading, center, onOverflow }

// --- [MODELS] --------------------------------------------------------------------------

@TaggedCodable public enum ProportionalSize: Hashable, Sendable {
    // --- [CASES]

    case fraction(ratio: Double)
    case points(value: Double)
    case fillRemaining

    // --- [RESOLUTION]

    func resolved(in available: Double, ratios: ClosedRange<Double>) -> Double? {
        switch self {
        case .fraction(let ratio): available * ratio.clamped(to: ratios)
        case .points(let value): value
        case .fillRemaining: nil
        }
    }
}

public enum OffsetTransition: Hashable, Sendable {
    case jump(target: Double)
    case spring(target: Double, initialVelocity: Double)
    case deceleration(velocity: Double)
    case edgeScroll(target: Double)

    public func rebased(by delta: Double) -> Self {
        switch self {
        case .jump(let target): .jump(target: target + delta)
        case .spring(let target, let velocity): .spring(target: target + delta, initialVelocity: velocity)
        case .deceleration: self
        case .edgeScroll(let target): .edgeScroll(target: target + delta)
        }
    }
}

public struct ViewportState: Hashable, Sendable {
    public let activeColumnIndex: Int
    public let viewOffset: Double
    public let transition: OffsetTransition?

    public init(activeColumnIndex: Int = 0, viewOffset: Double = 0, transition: OffsetTransition? = nil) {
        self.activeColumnIndex = activeColumnIndex
        self.viewOffset = viewOffset
        self.transition = transition
    }

    public func rebased(by delta: Double) -> Self { Self(activeColumnIndex: activeColumnIndex, viewOffset: viewOffset + delta, transition: transition?.rebased(by: delta)) }

    fileprivate func activating(_ index: Int) -> Self { Self(activeColumnIndex: index, viewOffset: viewOffset, transition: transition) }
}

public struct StripLayoutPolicy: Hashable, Sendable {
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
        self.weight = weight.isFinite ? Swift.max(.leastNormalMagnitude, weight) : 1
    }

    fileprivate func span(at level: Double) -> Double { (level * weight).clamped(to: min...max) }
}

public struct StripColumn<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: UUID
    public fileprivate(set) var style: StripColumnStyle
    public fileprivate(set) var widthPolicy: ProportionalSize
    public fileprivate(set) var heights: OrderedDictionary<WindowID, ProportionalSize>
    public fileprivate(set) var activeMemberIndex: Int

    public var members: [WindowID] { heights.keys.elements }

    fileprivate var activeEntry: (key: WindowID, value: ProportionalSize)? { heights.elements.element(at: activeMemberIndex) }

    fileprivate func removing(_ member: WindowID) -> Self? {
        let kept = heights.filter { entry in entry.key != member }
        return kept.isEmpty
            ? nil : Self(id: id, style: style, widthPolicy: widthPolicy, heights: kept, activeMemberIndex: kept.elements.clampedIndex(members.prefix(max(0, activeMemberIndex)).count { $0 != member }))
    }
}

extension StripColumn {
    public init(
        members: some Sequence<WindowID>, heights: [WindowID: ProportionalSize] = [:], id: UUID = UUID(), style: StripColumnStyle = .normal, widthPolicy: ProportionalSize = .fraction(ratio: 0.5),
        activeMemberIndex: Int = 0
    ) {
        let ordered = OrderedDictionary(members.map { member in (member, heights[member] ?? .fillRemaining) }, uniquingKeysWith: { first, _ in first })
        self.init(id: id, style: style, widthPolicy: widthPolicy, heights: ordered, activeMemberIndex: ordered.elements.clampedIndex(activeMemberIndex))
    }
}

public struct StripWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [STATE]

    public let columns: [StripColumn<WindowID>]
    public let viewport: ViewportState
    public let policy: StripLayoutPolicy

    public init(columns: [StripColumn<WindowID>] = [], viewport: ViewportState = ViewportState(), policy: StripLayoutPolicy = .standard) {
        self.columns = columns
        self.viewport = viewport.activating(columns.clampedIndex(viewport.activeColumnIndex))
        self.policy = policy
    }

    public var activeMember: WindowID? { activeColumn?.activeEntry?.key }

    private var activeIndex: Int? { columns.indices.element(at: viewport.activeColumnIndex) }

    private var activeColumn: StripColumn<WindowID>? { activeIndex.map { index in columns[index] } }

    // --- [LAYOUT]

    public func columnTracks(viewportWidth: Double, gap: Double, from origin: Double = 0) -> [(start: Double, length: Double)] {
        columns.map { column in max(policy.minimumColumnWidth, column.widthPolicy.resolved(in: viewportWidth - gap, ratios: 0.1...1) ?? viewportWidth) }.stacked(from: origin, gap: gap)
    }

    public func resolveLayout(in bounds: CGRect, gap: Double = 8, columnGap: Double = 8) -> [WindowID: CGRect] {
        let (gap, columnGap, top, height) = (max(0, gap), max(0, columnGap), Double(bounds.minY), Double(bounds.height))
        let tracks = columnTracks(viewportWidth: bounds.width, gap: columnGap, from: Double(bounds.minX) - viewport.viewOffset)
        let placed = zip(bounds.isFiniteNonEmpty ? columns : [], tracks).flatMap { (column: StripColumn<WindowID>, track: (start: Double, length: Double)) -> [(WindowID, CGRect)] in
            let rows: [(start: Double, length: Double)] =
                switch column.style {
                case .tabbed: column.members.map { _ in (start: top, length: max(1, height)) }
                case .normal:
                    column.heights.values.map { size in AxisSolveRequest(preferred: size.resolved(in: height, ratios: 0.05...2).map { max(1, $0) }, min: policy.minimumMemberHeight, max: height) }
                        .spans(in: height, gap: gap).stacked(from: top, gap: gap)
                }
            return zip(column.members, rows).map { member, row in (member, CGRect(x: track.start, y: row.start, width: track.length, height: row.length)) }
        }
        return Dictionary(placed) { _, last in last }
    }

    // --- [VIEWPORT]

    public func scrolling(to viewport: ViewportState) -> Self { Self(columns: columns, viewport: viewport, policy: policy) }

    public func focusingColumn(_ index: Int, viewportWidth: Double, gap: Double, alignment: ColumnAlignment = .onOverflow) -> Self {
        columnTracks(viewportWidth: viewportWidth, gap: gap).element(at: index).map { (track: (start: Double, length: Double)) -> Self in
            let target: Double =
                switch alignment {
                case .leading: track.start
                case .center: max(0, track.start - max(0, (viewportWidth - track.length) / 2))
                case .onOverflow: min(track.start, max(viewport.viewOffset, track.start + track.length - viewportWidth))
                }
            return springing(to: index, offset: target, velocity: 0)
        } ?? self
    }

    public func centeringActiveColumn(viewportWidth: Double, gap: Double) -> Self { focusingColumn(viewport.activeColumnIndex, viewportWidth: viewportWidth, gap: gap, alignment: .center) }

    public func settling(velocity: Double, viewportWidth: Double, gap: Double, dynamics: StripDynamicsPolicy = .standard) -> Self {
        let resting = viewport.viewOffset + dynamics.coast(velocity: velocity, at: .infinity).travel
        let nearest = columnTracks(viewportWidth: viewportWidth, gap: gap).indexed().min { lhs, rhs in abs(lhs.element.start - resting) < abs(rhs.element.start - resting) }
        return nearest.map { nearest in springing(to: nearest.index, offset: nearest.element.start, velocity: velocity) } ?? self
    }

    private func springing(to index: Int, offset: Double, velocity: Double) -> Self {
        scrolling(to: ViewportState(activeColumnIndex: index, viewOffset: offset, transition: .spring(target: offset, initialVelocity: velocity)))
    }

    // --- [COLUMNS]

    public func focusingMember(direction: DisplayDirection) -> Self {
        editingActiveColumn { column in column.activeMemberIndex = column.members.clampedIndex(column.activeMemberIndex + direction.step.dy) }
    }

    public func cyclingColumnWidth(presets: [ProportionalSize]) -> Self {
        activeColumn.flatMap { column in presets.firstIndex(of: column.widthPolicy).map { index in presets[(index + 1) % presets.count] } ?? presets.first }.map(resizingActiveColumn(to:)) ?? self
    }

    public func resizingActiveColumn(to widthPolicy: ProportionalSize) -> Self { editingActiveColumn { column in column.widthPolicy = widthPolicy } }

    public func togglingActiveColumnTabbed() -> Self {
        editingActiveColumn { column in
            column.style =
                switch column.style {
                case .normal: .tabbed
                case .tabbed: .normal
                }
        }
    }

    public func insertingColumn(_ column: StripColumn<WindowID>, at index: Int? = nil) -> Self {
        rearranging(activating: column.id) { columns in columns.insert(column, at: (index ?? viewport.activeColumnIndex + 1).clamped(to: 0...columns.count)) }
    }

    public func removingWindow(_ window: WindowID) -> Self { rearranging { columns in columns = columns.compactMap { column in column.removing(window) } } }

    public func movingActiveColumn(by offset: Int) -> Self {
        activeIndex.map { index in rearranging { next in next.insert(next.remove(at: index), at: columns.clampedIndex(index + offset)) } } ?? self
    }

    public func consumingNeighbor(direction: DisplayDirection) -> Self {
        switch (activeColumn, columns.element(at: viewport.activeColumnIndex + direction.step.dx)?.activeEntry) {
        case let (receiver?, moved?) where !receiver.members.contains(moved.key):
            removingWindow(moved.key).editingActiveColumn { column in column.activeMemberIndex = column.heights.updateValue(moved.value, forKey: moved.key, insertingAt: column.heights.count).index }
        case (.some, _), (nil, _): self
        }
    }

    public func expellingActiveMember() -> Self {
        switch (activeColumn, activeColumn?.activeEntry) {
        case let (column?, moved?) where column.members.count > 1:
            removingWindow(moved.key).insertingColumn(StripColumn(members: [moved.key], heights: [moved.key: moved.value], widthPolicy: column.widthPolicy))
        case (.some, _), (nil, _): self
        }
    }

    private func editingActiveColumn(_ edit: (inout StripColumn<WindowID>) -> Void) -> Self { activeIndex.map { index in rearranging { edit(&$0[index]) } } ?? self }

    private func rearranging(activating id: UUID? = nil, _ edit: (inout [StripColumn<WindowID>]) -> Void) -> Self {
        var next = columns
        edit(&next)
        let active = id ?? activeColumn?.id
        return Self(columns: next, viewport: viewport.activating(next.firstIndex { column in column.id == active } ?? viewport.activeColumnIndex), policy: policy)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [AxisSolveRequest] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let usable = Swift.max(0, availableSpace - Swift.max(0, gap) * Double(count - 1))
        let preferred = map { request in request.preferred.map { value in value.clamped(to: request.min...request.max) } }
        let slack = zip(self, preferred).reduce(usable) { remaining, pair in remaining - (pair.1 ?? pair.0.min) }
        let boxes = zip(self, preferred).map { (request: AxisSolveRequest, span: Double?) -> AxisSolveRequest in
            switch (slack, span) {
            case (..<0, _): AxisSolveRequest(min: request.min, max: span ?? request.min, weight: span ?? request.min)
            case (_, let span?): AxisSolveRequest(min: span, max: span)
            case (_, nil): request
            }
        }
        let filled = { (level: Double) -> Double in boxes.reduce(0) { total, box in total + box.span(at: level) } }
        let breaks: [Double] = boxes.flatMap { (box: AxisSolveRequest) -> [Double] in [box.min / box.weight, box.max / box.weight] }.filter(\.isFinite)
        let levels: [Double] = (breaks + [0]).sorted()
        let upper = levels.partitioningIndex { level in filled(level) >= usable }
        let lower = (level: levels[Swift.max(0, upper - 1)], filled: filled(levels[Swift.max(0, upper - 1)]))
        let level: Double =
            switch upper {
            case levels.startIndex: 0
            case levels.endIndex: lower.level + (usable - lower.filled) / boxes.filter { box in box.max == .infinity }.reduce(0) { total, box in total + box.weight }
            default: lower.level + (usable - lower.filled) * (levels[upper] - lower.level) / (filled(levels[upper]) - lower.filled)
            }
        return boxes.map { box in box.span(at: level) }
    }
}

extension RandomAccessCollection where Index == Int {
    fileprivate func element(at index: Int) -> Element? { indices.contains(index) ? self[index] : nil }

    fileprivate func clampedIndex(_ index: Int) -> Int { index.clamped(to: startIndex...Swift.max(startIndex, endIndex - 1)) }
}
