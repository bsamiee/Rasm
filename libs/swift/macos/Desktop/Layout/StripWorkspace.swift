internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripColumnStyle: Sendable {
    case normal
    case tabbed
}

public enum ColumnAlignment: Sendable {
    case leading
    case center
    case onOverflow
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedCodable public enum ProportionalSize: Hashable, Sendable {
    // --- [CASES]

    case fraction(ratio: Double)
    case points(value: Double)
    case fillRemaining

    // --- [RESOLUTION]

    func resolved(in available: Double, ratios: ClosedRange<Double>) -> Double? {
        switch self {
        case .fraction(let ratio): available * Swift.min(Swift.max(ratio, ratios.lowerBound), ratios.upperBound)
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

public struct StripLayoutPolicy: Codable, Hashable, Sendable {
    public let minimumColumnWidth: Double
    public let minimumMemberHeight: Double

    public static let standard = Self()

    public init(minimumColumnWidth: Double = 100, minimumMemberHeight: Double = 60) {
        self.minimumColumnWidth = max(0, minimumColumnWidth)
        self.minimumMemberHeight = max(0, minimumMemberHeight)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            minimumColumnWidth: fields.decodeField(forKey: .minimumColumnWidth, as: Double?.self) ?? Self.standard.minimumColumnWidth,
            minimumMemberHeight: fields.decodeField(forKey: .minimumMemberHeight, as: Double?.self) ?? Self.standard.minimumMemberHeight)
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

    fileprivate func span(at level: Double) -> Double { Swift.min(Swift.max(level * weight, min), max) }
}

public struct StripColumn<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let id: UUID
    public fileprivate(set) var style: StripColumnStyle
    public fileprivate(set) var widthPolicy: ProportionalSize
    public fileprivate(set) var heights: OrderedDictionary<WindowID, ProportionalSize>
    public fileprivate(set) var activeMemberIndex: Int

    public var members: [WindowID] { heights.keys.elements }

    fileprivate var activeEntry: (key: WindowID, value: ProportionalSize)? { heights.elements.element(at: activeMemberIndex) }

    fileprivate func removing(_ member: WindowID) -> Self? { retaining { candidate in candidate != member } }

    fileprivate func retaining(_ includes: (WindowID) -> Bool) -> Self? {
        let kept = heights.filter { entry in includes(entry.key) }
        return kept.isEmpty
            ? nil : Self(id: id, style: style, widthPolicy: widthPolicy, heights: kept, activeMemberIndex: kept.elements.clampedIndex(members.prefix(max(0, activeMemberIndex)).count(where: includes)))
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
    public let axis: LayoutAxis

    public init(columns: [StripColumn<WindowID>] = [], viewport: ViewportState = ViewportState(), policy: StripLayoutPolicy = .standard, axis: LayoutAxis = .horizontal) {
        self.columns = columns
        self.viewport = viewport.activating(columns.clampedIndex(viewport.activeColumnIndex))
        self.policy = policy
        self.axis = axis
    }

    public var activeMember: WindowID? { activeColumn?.activeEntry?.key }

    package var backgroundTabs: [WindowID: WindowID] {
        let pairs = columns.flatMap { column -> [(WindowID, WindowID)] in
            switch (column.style, column.activeEntry?.key) {
            case (.tabbed, let active?): column.members.compactMap { $0 == active ? nil : ($0, active) }
            default: []
            }
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }

    package func retaining(_ includes: (WindowID) -> Bool, viewportWidth: Double, gap: Double) -> Self {
        let firstFiltered = columns.firstIndex { column in column.heights.isEmpty || !column.heights.keys.allSatisfy(includes) }
        return firstFiltered.map { index in
            let inhabited = Array(columns.prefix(index)) + columns[index...].compactMap { column in column.retaining(includes) }
            let active =
                activeColumn.flatMap { selection in inhabited.firstIndex { column in column.id == selection.id } }
                ?? inhabited.clampedIndex(columns.prefix(viewport.activeColumnIndex).count { column in column.members.contains(where: includes) })
            let projected = Self(columns: inhabited, viewport: viewport.activating(active), policy: policy, axis: axis)
            let oldTracks = columnTracks(viewportWidth: viewportWidth, gap: gap)
            let newTracks = projected.columnTracks(viewportWidth: viewportWidth, gap: gap)
            let delta = newTracks.element(at: active).map { track in track.start - (oldTracks.element(at: viewport.activeColumnIndex)?.start ?? 0) } ?? 0
            return projected.scrolling(to: projected.viewport.rebased(by: delta))
        } ?? self
    }

    private var activeIndex: Int? { columns.indices.element(at: viewport.activeColumnIndex) }

    private var activeColumn: StripColumn<WindowID>? { activeIndex.map { index in columns[index] } }

    // --- [LAYOUT]

    public struct Geometry: Equatable, Sendable {
        fileprivate let axis: LayoutAxis
        fileprivate let size: CGSize
        fileprivate let policy: StripLayoutPolicy
        fileprivate let gap: Double
        fileprivate let columnGap: Double
        fileprivate let columns: [StripColumn<WindowID>]
        fileprivate let frames: [WindowID: CGRect]

        fileprivate func matches(_ workspace: StripWorkspace, size: CGSize, gap: Double, columnGap: Double) -> Bool {
            axis == workspace.axis && self.size == size && policy == workspace.policy && self.gap == gap && self.columnGap == columnGap && columns.count == workspace.columns.count
                && zip(columns, workspace.columns).allSatisfy { previous, current in
                    previous.widthPolicy == current.widthPolicy && previous.style == current.style && previous.heights == current.heights
                }
        }

        public func frames(in bounds: CGRect, at offset: Double) -> [WindowID: CGRect] {
            let translation = CGVector(dx: axis == .horizontal ? bounds.minX - offset : bounds.minX, dy: axis == .vertical ? bounds.minY - offset : bounds.minY)
            return bounds.size == size && bounds.isFiniteNonEmpty ? frames.mapValues { frame in frame.offsetBy(dx: translation.dx, dy: translation.dy) } : [:]
        }
    }

    public func columnTracks(viewportWidth: Double, gap: Double, from origin: Double = 0) -> [(start: Double, length: Double)] {
        let spacing = max(0, gap)
        return columns.map { column in
            let width = column.widthPolicy.resolved(in: max(0, viewportWidth - spacing), ratios: 0.1...1) ?? viewportWidth
            return width.isFinite ? max(policy.minimumColumnWidth, width) : policy.minimumColumnWidth
        }.stacked(from: origin, gap: spacing)
    }

    public func geometry(in bounds: CGRect, gap: Double = 8, columnGap: Double = 8, reusing solved: Geometry? = nil) -> Geometry {
        let far = axis.lanes.edges.far
        let (gap, columnGap) = (max(0, gap), max(0, columnGap))
        let size = bounds.isFiniteNonEmpty ? bounds.size : .zero
        switch solved {
        case let solved? where solved.matches(self, size: size, gap: gap, columnGap: columnGap): return solved
        default:
            let (width, height) = (size[keyPath: axis.lanes.length], size[keyPath: axis.opposite.lanes.length])
            let tracks = size == .zero ? [] : columnTracks(viewportWidth: width, gap: columnGap)
            let placed = zip(columns, tracks).flatMap { (column: StripColumn<WindowID>, track: (start: Double, length: Double)) -> [(WindowID, CGRect)] in
                let rows: [(start: Double, length: Double)] =
                    switch column.style {
                    case .tabbed: column.members.map { _ in (start: 0, length: max(1, height)) }
                    case .normal:
                        column.heights.values.map { size in AxisSolveRequest(preferred: size.resolved(in: height, ratios: 0.05...2).map { max(1, $0) }, min: policy.minimumMemberHeight, max: height) }
                            .spans(in: height, gap: gap).stacked(gap: gap)
                    }
                return zip(column.members, rows).map { member, row in (member, CGRect(x: track.start, y: row.start, width: track.length, height: row.length).facing(far)) }
            }
            return Geometry(axis: axis, size: size, policy: policy, gap: gap, columnGap: columnGap, columns: columns, frames: Dictionary(placed) { _, last in last })
        }
    }

    public func resolveLayout(in bounds: CGRect, gap: Double = 8, columnGap: Double = 8) -> [WindowID: CGRect] {
        geometry(in: bounds, gap: gap, columnGap: columnGap).frames(in: bounds, at: viewport.viewOffset)
    }

    // --- [VIEWPORT]

    public func scrolling(to viewport: ViewportState) -> Self { Self(columns: columns, viewport: viewport, policy: policy, axis: axis) }

    package func oriented(on axis: LayoutAxis, viewportLength: Double, gap: Double) -> Self {
        axis == self.axis
            ? self
            : Self(columns: columns, viewport: ViewportState(activeColumnIndex: viewport.activeColumnIndex), policy: policy, axis: axis).focusingColumn(
                viewport.activeColumnIndex, viewportWidth: viewportLength, gap: gap)
    }

    package func focusing(_ member: WindowID) -> Self {
        location(of: member).map { location in scrolling(to: viewport.activating(location.column)).editingActiveColumn { column in column.activeMemberIndex = location.member } } ?? self
    }

    package func adjacent(to member: WindowID, direction: DisplayDirection) -> WindowID? {
        location(of: member).flatMap { location in
            let step = direction.step
            let delta = step.dx + step.dy
            return direction.axis == axis ? columns.element(at: location.column + delta)?.activeEntry?.key : columns[location.column].members.element(at: location.member + delta)
        }
    }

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
        let step = direction.step
        return direction.axis == axis ? self : editingActiveColumn { column in column.activeMemberIndex = column.members.clampedIndex(column.activeMemberIndex + step.dx + step.dy) }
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
        rearranging(activating: column.id) { columns in columns.insert(column, at: Swift.min(Swift.max(index ?? viewport.activeColumnIndex + 1, 0), columns.count)) }
    }

    public func removingWindow(_ window: WindowID) -> Self { rearranging { columns in columns = columns.compactMap { column in column.removing(window) } } }

    public func movingActiveColumn(by offset: Int) -> Self {
        activeIndex.map { index in
            let destination = columns.clampedIndex(index + min(max(-columns.count, offset), columns.count))
            return rearranging { next in next.insert(next.remove(at: index), at: destination) }
        } ?? self
    }

    package func moving(_ source: WindowID, past target: WindowID, direction: DisplayDirection) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let sourceIndex?, let targetIndex?) where sourceIndex.column != targetIndex.column: focusing(source).movingActiveColumn(by: targetIndex.column - sourceIndex.column)
        case (_?, let targetIndex?) where source != target:
            focusing(source).editingActiveColumn { column in
                column.heights.move(keys: [source], to: targetIndex.member + (direction == .right || direction == .down ? 1 : 0))
                column.activeMemberIndex = targetIndex.member
            }
        case (_, _): self
        }
    }

    package func swapping(_ source: WindowID, with target: WindowID) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let sourceIndex?, let targetIndex?) where source != target:
            rearranging { next in
                next = next.enumerated().map { index, column in
                    switch index {
                    case sourceIndex.column, targetIndex.column:
                        let members = column.members.map { member in member == source ? target : member == target ? source : member }
                        let heights = Dictionary(uniqueKeysWithValues: zip(members, column.heights.values))
                        return StripColumn(members: members, heights: heights, id: column.id, style: column.style, widthPolicy: column.widthPolicy, activeMemberIndex: column.activeMemberIndex)
                    default: return column
                    }
                }
            }.focusing(source)
        case (_, _): self
        }
    }

    package func dropping(_ zone: DropZone, dragging source: WindowID, onto target: WindowID, newColumnID: UUID, stackLimit: Int) -> Self {
        switch (location(of: source), location(of: target), source != target) {
        case (let from?, let to?, true):
            let original = columns[from.column]
            let height = original.heights[source] ?? .fillRemaining
            let shortened = removingWindow(source).focusing(target)
            return switch zone {
            case .centerSwap: swapping(source, with: target)
            case .centerStack where from.column != to.column && columns[to.column].members.count < stackLimit:
                shortened.editingActiveColumn { column in
                    column.style = .tabbed
                    column.activeMemberIndex = column.heights.updateValue(height, forKey: source, insertingAt: column.heights.count).index
                }
            case .centerStack: self
            case .split(let edge) where edge.axis == axis:
                shortened.insertingColumn(
                    StripColumn(members: [source], heights: [source: height], id: newColumnID, widthPolicy: original.widthPolicy),
                    at: shortened.viewport.activeColumnIndex + (edge == axis.lanes.edges.far ? 1 : 0))
            case .split(let edge):
                shortened.editingActiveColumn { column in
                    column.style = .normal
                    let index = column.activeMemberIndex + (edge == axis.opposite.lanes.edges.far ? 1 : 0)
                    column.activeMemberIndex = column.heights.updateValue(height, forKey: source, insertingAt: index).index
                }
            }
        case (_, _, _): return self
        }
    }

    private func location(of member: WindowID) -> (column: Int, member: Int)? {
        columns.indexed().firstNonNil { index, column in column.heights.index(forKey: member).map { memberIndex in (index, memberIndex) } }
    }

    public func consumingNeighbor(direction: DisplayDirection) -> Self {
        direction.axis == axis ? activeMember.flatMap { member in adjacent(to: member, direction: direction) }.map(consuming(_:)) ?? self : self
    }

    package func consuming(_ member: WindowID) -> Self {
        switch (activeColumn, location(of: member)) {
        case (let receiver?, let source?) where source.column != viewport.activeColumnIndex && !receiver.members.contains(member):
            let height = columns[source.column].heights.elements[source.member].value
            return removingWindow(member).editingActiveColumn { column in column.activeMemberIndex = column.heights.updateValue(height, forKey: member, insertingAt: column.heights.count).index }
        case (_, _): return self
        }
    }

    public func expellingActiveMember(columnID: UUID = UUID()) -> Self {
        switch (activeColumn, activeColumn?.activeEntry) {
        case (let column?, let moved?) where column.members.count > 1:
            removingWindow(moved.key).insertingColumn(StripColumn(members: [moved.key], heights: [moved.key: moved.value], id: columnID, widthPolicy: column.widthPolicy))
        case (.some, _), (nil, _): self
        }
    }

    private func editingActiveColumn(_ edit: (inout StripColumn<WindowID>) -> Void) -> Self { activeIndex.map { index in rearranging { edit(&$0[index]) } } ?? self }

    private func rearranging(activating id: UUID? = nil, _ edit: (inout [StripColumn<WindowID>]) -> Void) -> Self {
        var next = columns
        edit(&next)
        let active = id ?? activeColumn?.id
        return Self(columns: next, viewport: viewport.activating(next.firstIndex { column in column.id == active } ?? viewport.activeColumnIndex), policy: policy, axis: axis)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [AxisSolveRequest] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let usable = Swift.max(0, availableSpace - Swift.max(0, gap) * Double(count - 1))
        let preferred = map { request in request.preferred.map { value in Swift.min(Swift.max(value, request.min), request.max) } }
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

    fileprivate func clampedIndex(_ index: Int) -> Int { Swift.min(Swift.max(index, startIndex), Swift.max(startIndex, endIndex - 1)) }
}
