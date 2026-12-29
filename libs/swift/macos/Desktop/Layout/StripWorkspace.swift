internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable public enum ProportionalSize: Hashable, Sendable {
    case fraction(ratio: Double)
    case points(value: Double)
    case fillRemaining

    func resolved(in available: Double, ratios: ClosedRange<Double>) -> Double? {
        switch self {
        case .fraction(let ratio): available * min(max(ratio, ratios.lowerBound), ratios.upperBound)
        case .points(let value): value
        case .fillRemaining: nil
        }
    }
}

public struct SpanConstraint: Hashable, Sendable {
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

@MemberwiseInit(.public) public struct StripViewport: Hashable, Sendable {
    @Init(default: 0) public let activeColumnIndex: Int
    @Init(default: 0.0) public let offset: Double
    @Init(default: 0.0) public let velocity: Double
}

@DefaultedCodable @MemberwiseInit(.public) public struct StripLayoutPolicy: Hashable, Sendable {
    public var axis: LayoutAxis? = nil
    public var gap: Double? = nil
    public var columnGap: Double? = nil
    public var minimumColumnWidth: Double = 100
    public var minimumMemberHeight: Double = 60
    public var columnWidthRatios: ClosedRange<Double> = 0.1...1
    public var memberHeightRatios: ClosedRange<Double> = 0.05...2
}

public struct StripColumn<WindowID: Hashable & Sendable>: Hashable, Identifiable, Sendable {
    public enum Style: Sendable {
        case normal
        case tabbed
    }

    public let id: UUID
    public fileprivate(set) var style: Style
    public fileprivate(set) var width: ProportionalSize
    public fileprivate(set) var heights: OrderedDictionary<WindowID, ProportionalSize>
    public fileprivate(set) var activeMemberIndex: Int

    public var members: [WindowID] { heights.keys.elements }

    public var activeMember: WindowID? { heights.keys.element(at: activeMemberIndex) }

    fileprivate func retaining(_ includes: (WindowID) -> Bool) -> Self? {
        let kept = heights.filter { entry in includes(entry.key) }
        let active = activeMember.flatMap(kept.index(forKey:)) ?? kept.keys.clampedIndex(members.prefix(max(0, activeMemberIndex)).count(where: kept.keys.contains))
        return kept.isEmpty ? nil : Self(id: id, style: style, width: width, heights: kept, activeMemberIndex: active)
    }

    fileprivate mutating func activate(_ member: WindowID, height: ProportionalSize, at index: Int) { activeMemberIndex = heights.updateValue(height, forKey: member, insertingAt: index).index }
}

extension StripColumn {
    public init(
        members: some Sequence<WindowID>, heights: [WindowID: ProportionalSize] = [:], id: UUID = UUID(), style: Style = .normal, width: ProportionalSize = .fraction(ratio: 0.5),
        activeMemberIndex: Int = 0
    ) {
        let ordered = OrderedDictionary(members.map { member in (member, heights[member] ?? .fillRemaining) }, uniquingKeysWith: { first, _ in first })
        self.init(id: id, style: style, width: width, heights: ordered, activeMemberIndex: ordered.keys.clampedIndex(activeMemberIndex))
    }
}

private struct StripExtent: Hashable, Sendable {
    let size: CGSize
    let policy: StripLayoutPolicy

    init(size: CGSize, policy: StripLayoutPolicy) { (self.size, self.policy) = (size.isPositiveFinite ? size : .zero, policy) }

    var axis: LayoutAxis { policy.axis ?? LayoutAxis(splitting: CGRect(origin: .zero, size: size)) }
    var gap: Double { max(0, policy.gap ?? 0) }
    var columnGap: Double { max(0, policy.columnGap ?? gap) }
    var length: Double { size[keyPath: axis.lanes.length] }
    var breadth: Double { size[keyPath: axis.opposite.lanes.length] }
}

public struct StripWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public enum Alignment: Sendable {
        case leading
        case center
        case onOverflow
    }

    public struct Geometry: Equatable, Sendable {
        fileprivate let extent: StripExtent
        fileprivate let columns: IdentifiedArrayOf<StripColumn<WindowID>>
        fileprivate let frames: [WindowID: CGRect]

        public func frames(from origin: CGPoint = .zero, at offset: Double) -> [WindowID: CGRect] {
            let (dx, dy) = extent.axis == .horizontal ? (origin.x - offset, origin.y) : (origin.x, origin.y - offset)
            return frames.mapValues { frame in frame.offsetBy(dx: dx, dy: dy) }
        }
    }

    public let columns: IdentifiedArrayOf<StripColumn<WindowID>>
    public let viewport: StripViewport
    private let extent: StripExtent

    public init(columns: [StripColumn<WindowID>] = [], viewport: StripViewport = StripViewport(), in size: CGSize, policy: StripLayoutPolicy = StripLayoutPolicy()) {
        self.init(columns: IdentifiedArray(columns) { first, _ in first }, viewport: viewport, extent: StripExtent(size: size, policy: policy))
    }

    private init(columns: IdentifiedArrayOf<StripColumn<WindowID>>, viewport: StripViewport, extent: StripExtent) {
        self.columns = columns
        self.viewport = StripViewport(activeColumnIndex: columns.clampedIndex(viewport.activeColumnIndex), offset: viewport.offset, velocity: viewport.velocity)
        self.extent = extent
    }

    public var axis: LayoutAxis { extent.axis }

    public var viewportLength: Double { extent.length }

    public var activeColumn: StripColumn<WindowID>? { columns.element(at: viewport.activeColumnIndex) }

    public var activeMember: WindowID? { activeColumn?.activeMember }

    public var backgroundTabs: [WindowID: WindowID] {
        let pairs = columns.filter { column in column.style == .tabbed }.flatMap { (column: StripColumn<WindowID>) -> [(WindowID, WindowID)] in
            column.activeMember.map { active in column.members.filter { member in member != active }.map { member in (member, active) } } ?? []
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }

    private func location(of member: WindowID) -> (column: Int, member: Int)? {
        columns.indexed().firstNonNil { index, column in column.heights.index(forKey: member).map { memberIndex in (index, memberIndex) } }
    }

    private func editingActiveColumn(_ edit: (inout StripColumn<WindowID>) -> Void) -> Self { columns.isEmpty ? self : rearranging { columns in edit(&columns[viewport.activeColumnIndex]) } }

    private func rearranging(activating id: UUID? = nil, _ edit: (inout IdentifiedArrayOf<StripColumn<WindowID>>) -> Void) -> Self {
        var next = columns
        edit(&next)
        let active = (id ?? activeColumn?.id).flatMap { id in next.index(id: id) } ?? viewport.activeColumnIndex
        return Self(columns: next, viewport: StripViewport(activeColumnIndex: active, offset: viewport.offset, velocity: viewport.velocity), extent: extent)
    }

    // --- [LAYOUT]

    public var tracks: [(start: Double, length: Double)] {
        extent.size == .zero
            ? []
            : columns.map { column in
                let width = column.width.resolved(in: max(0, extent.length - extent.columnGap), ratios: extent.policy.columnWidthRatios) ?? extent.length
                return width.isFinite ? max(extent.policy.minimumColumnWidth, width) : extent.policy.minimumColumnWidth
            }.stacked(gap: extent.columnGap)
    }

    public func geometry(reusing solved: Geometry? = nil) -> Geometry {
        switch solved {
        case let solved? where solved.extent == extent && solved.columns.elementsEqual(columns) { old, new in old.width == new.width && old.style == new.style && old.heights == new.heights }:
            return solved
        case .some, nil:
            let (far, breadth) = (axis.lanes.edges.far, extent.breadth)
            let placed = zip(columns, tracks).flatMap { (column: StripColumn<WindowID>, track: (start: Double, length: Double)) -> [(WindowID, CGRect)] in
                let rows: [(start: Double, length: Double)] =
                    switch column.style {
                    case .tabbed: column.members.map { _ in (start: 0, length: max(1, breadth)) }
                    case .normal:
                        column.heights.values.map { height in
                            SpanConstraint(preferred: height.resolved(in: breadth, ratios: extent.policy.memberHeightRatios).map { max(1, $0) }, min: extent.policy.minimumMemberHeight, max: breadth)
                        }.spans(in: breadth, gap: extent.gap).stacked(gap: extent.gap)
                    }
                return zip(column.members, rows).map { member, row in (member, CGRect(x: track.start, y: row.start, width: track.length, height: row.length).facing(far)) }
            }
            return Geometry(extent: extent, columns: columns, frames: Dictionary(placed) { _, last in last })
        }
    }

    public func frames(from origin: CGPoint = .zero) -> [WindowID: CGRect] { geometry().frames(from: origin, at: viewport.offset) }

    // --- [VIEWPORT]

    public func fitted(to size: CGSize, policy: StripLayoutPolicy? = nil) -> Self {
        let next = Self(columns: columns, viewport: viewport, extent: StripExtent(size: size, policy: policy ?? extent.policy))
        return next.extent == extent ? self : next.aligning(viewport.activeColumnIndex, with: self).focusingColumn()
    }

    public func following(_ projection: Self) -> Self? { projection.activeColumn.flatMap { column in columns.index(id: column.id) }.map { index in aligning(index, with: projection) } }

    public func scrolling(to viewport: StripViewport) -> Self { Self(columns: columns, viewport: viewport, extent: extent) }

    public func focusingColumn(_ index: Int? = nil, alignment: Alignment = .onOverflow) -> Self {
        let index = index ?? viewport.activeColumnIndex
        return tracks.element(at: index).map { track in
            let offset: Double =
                switch alignment {
                case .leading: track.start
                case .center: max(0, track.start - max(0, (extent.length - track.length) / 2))
                case .onOverflow: min(track.start, max(viewport.offset, track.start + track.length - extent.length))
                }
            return scrolling(to: StripViewport(activeColumnIndex: index, offset: offset))
        } ?? self
    }

    public func settling(velocity: Double, dynamics: StripDynamicsPolicy = StripDynamicsPolicy()) -> Self {
        let resting = viewport.offset + dynamics.deceleration.displacement(velocity, at: .infinity)
        let nearest = tracks.indexed().min { lhs, rhs in abs(lhs.element.start - resting) < abs(rhs.element.start - resting) }
        return nearest.map { index, track in scrolling(to: StripViewport(activeColumnIndex: index, offset: track.start, velocity: velocity)) } ?? self
    }

    private func aligning(_ index: Int, with other: Self) -> Self {
        let shift = other.tracks.element(at: other.viewport.activeColumnIndex).flatMap { previous in tracks.element(at: index).map { track in track.start - previous.start } } ?? 0
        return scrolling(to: StripViewport(activeColumnIndex: index, offset: other.viewport.offset + shift, velocity: other.viewport.velocity))
    }

    // --- [FOCUS]

    public func focusing(_ member: WindowID) -> Self {
        location(of: member).map { location in rearranging(activating: columns[location.column].id) { columns in columns[location.column].activeMemberIndex = location.member } } ?? self
    }

    public func neighbor(of member: WindowID? = nil, toward direction: Direction) -> WindowID? {
        (member ?? activeMember).flatMap(location).flatMap { location in
            let step = direction.step.dx + direction.step.dy
            return direction.axis == axis ? columns.element(at: location.column + step)?.activeMember : columns[location.column].heights.keys.element(at: location.member + step)
        }
    }

    // --- [COLUMNS]

    public func cyclingColumnWidth(presets: [ProportionalSize]) -> Self {
        activeColumn.flatMap { column in presets.firstIndex(of: column.width).map { index in presets[(index + 1) % presets.count] } ?? presets.first }.map(resizingActiveColumn(to:)) ?? self
    }

    public func resizingActiveColumn(to width: ProportionalSize) -> Self { editingActiveColumn { column in column.width = width } }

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
        rearranging(activating: column.id) { columns in columns.insert(column, at: min(max(index ?? viewport.activeColumnIndex + 1, 0), columns.count)) }
    }

    public func movingActiveColumn(by offset: Int) -> Self {
        let source = viewport.activeColumnIndex
        let destination = columns.clampedIndex(source + min(max(-columns.count, offset), columns.count))
        return columns.isEmpty ? self : rearranging { columns in columns.insert(columns.remove(at: source), at: destination) }
    }

    // --- [MEMBERS]

    public func retaining(_ includes: (WindowID) -> Bool) -> Self {
        let kept = IdentifiedArray(uniqueElements: columns.compactMap { column in column.retaining(includes) })
        let active = activeColumn.flatMap { column in kept.index(id: column.id) } ?? kept.clampedIndex(columns.prefix(viewport.activeColumnIndex).count { column in kept[id: column.id] != nil })
        return kept == columns ? self : Self(columns: kept, viewport: viewport, extent: extent).aligning(active, with: self)
    }

    public func moving(_ source: WindowID, past target: WindowID) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let from?, let to?) where from.column != to.column: focusing(source).movingActiveColumn(by: to.column - from.column)
        case (let from?, let to?) where from.member != to.member:
            focusing(source).editingActiveColumn { column in
                column.heights.move(keys: [source], to: to.member + (from.member < to.member ? 1 : 0))
                column.activeMemberIndex = to.member
            }
        case (_, _): self
        }
    }

    public func swapping(_ source: WindowID, with target: WindowID) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let from?, let to?) where source != target:
            rearranging { next in
                [(from, target), (to, source)].uniqued(on: { location, _ in location.column }).forEach { location, replacement in
                    let (column, index) = location
                    switch columns[column].heights.index(forKey: replacement) {
                    case let other?:
                        next[column].heights.swapAt(index, other)
                        next[column].heights.values.swapAt(index, other)
                    case nil: next[column].heights.replaceElement(at: index, withKey: replacement, value: columns[column].heights.values[index])
                    }
                }
            }.focusing(source)
        case (_, _): self
        }
    }

    public func dropping(_ zone: DropZone, dragging source: WindowID, onto target: WindowID, newColumnID: UUID = UUID(), stackLimit: Int = .max) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let from?, let to?) where source != target:
            let height = columns[from.column].heights.values[from.member]
            var shortened: Self { retaining { member in member != source }.focusing(target) }
            switch zone {
            case .centerSwap: return swapping(source, with: target)
            case .centerStack where from.column != to.column && columns[to.column].heights.count < stackLimit:
                return shortened.editingActiveColumn { column in
                    column.style = .tabbed
                    column.activate(source, height: height, at: column.heights.count)
                }
            case .centerStack: return self
            case .split(let edge):
                let destination = shortened
                let offset = edge == edge.axis.lanes.edges.far ? 1 : 0
                return switch edge.axis {
                case axis where destination.columns[id: newColumnID] == nil:
                    destination.insertingColumn(
                        StripColumn(members: [source], heights: [source: height], id: newColumnID, width: columns[from.column].width), at: destination.viewport.activeColumnIndex + offset)
                case axis: self
                default:
                    destination.editingActiveColumn { column in
                        column.style = .normal
                        column.activate(source, height: height, at: column.activeMemberIndex + offset)
                    }
                }
            }
        case (_, _): return self
        }
    }

    public func consuming(_ member: WindowID) -> Self {
        switch location(of: member) {
        case let source? where activeColumn?.heights[member] == nil:
            let height = columns[source.column].heights.values[source.member]
            return retaining { candidate in candidate != member }.editingActiveColumn { column in column.activate(member, height: height, at: column.heights.count) }
        case .some, nil: return self
        }
    }

    public func expellingActiveMember(columnID: UUID = UUID()) -> Self {
        switch (activeColumn, activeMember) {
        case (let column?, let member?) where column.heights.count > 1 && columns[id: columnID] == nil:
            retaining { candidate in candidate != member }.insertingColumn(
                StripColumn(members: [member], heights: [member: column.heights.values[column.activeMemberIndex]], id: columnID, width: column.width))
        case (_, _): self
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [SpanConstraint] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let usable = Swift.max(0, availableSpace - Swift.max(0, gap) * Double(count - 1))
        let preferred = map { constraint in constraint.preferred.map { value in Swift.min(Swift.max(value, constraint.min), constraint.max) } }
        let slack = zip(self, preferred).reduce(usable) { remaining, pair in remaining - (pair.1 ?? pair.0.min) }
        let boxes = zip(self, preferred).map { (constraint: SpanConstraint, span: Double?) -> SpanConstraint in
            switch (slack, span) {
            case (..<0, _): SpanConstraint(min: constraint.min, max: span ?? constraint.min, weight: span ?? constraint.min)
            case (_, let span?): SpanConstraint(min: span, max: span)
            case (_, nil): constraint
            }
        }
        let filled = { (level: Double) -> Double in boxes.reduce(0) { total, box in total + box.span(at: level) } }
        let breaks: [Double] = boxes.flatMap { (box: SpanConstraint) -> [Double] in [box.min / box.weight, box.max / box.weight] }.filter(\.isFinite)
        let levels: [Double] = (breaks + [0]).sorted()
        let upper = levels.partitioningIndex { level in filled(level) >= usable }
        let lower = levels[Swift.max(0, upper - 1)]
        let baseline = filled(lower)
        let level: Double =
            switch upper {
            case levels.startIndex: 0
            case levels.endIndex: lower + (usable - baseline) / boxes.lazy.filter { box in box.max == .infinity }.reduce(0) { total, box in total + box.weight }
            default: lower + (usable - baseline) * (levels[upper] - lower) / (filled(levels[upper]) - baseline)
            }
        return boxes.map { box in box.span(at: level) }
    }
}

extension RandomAccessCollection where Index == Int {
    func element(at index: Int) -> Element? { indices.contains(index) ? self[index] : nil }

    fileprivate func clampedIndex(_ index: Int) -> Int { Swift.min(Swift.max(index, startIndex), Swift.max(startIndex, endIndex - 1)) }
}
