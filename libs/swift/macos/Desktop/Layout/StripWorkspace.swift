internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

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
        let kept = heights.elements.omitting { entry in !includes(entry.key) }.map { entries in OrderedDictionary(uniqueKeysWithValues: entries) } ?? heights
        let active = activeMember.flatMap(kept.index(forKey:)) ?? kept.keys.clampedIndex(members.prefix(activeMemberIndex).count(where: kept.keys.contains))
        return kept.isEmpty ? nil : Self(id: id, style: style, width: width, heights: kept, activeMemberIndex: active)
    }

    fileprivate func rows(in extent: StripExtent) -> [(start: Double, length: Double)] {
        switch style {
        case .tabbed: heights.map { _ in (start: 0, length: max(1, extent.breadth)) }
        case .normal:
            heights.values.map { height in
                let preferred = height.resolved(in: extent.breadth, ratios: extent.policy.memberHeightRatios).map { length in max(1, length) }
                return SpanConstraint(preferred: preferred, min: extent.policy.minimumMemberHeight, max: extent.breadth)
            }.spans(in: extent.breadth, gap: extent.gap).stacked(gap: extent.gap)
        }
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

public struct StripWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public enum Alignment: Sendable {
        case leading
        case center
        case onOverflow
    }

    public struct Geometry: Equatable, Sendable {
        private let extent: StripExtent
        private let columns: IdentifiedArrayOf<StripColumn<WindowID>>
        private let frames: [WindowID: CGRect]
        package let tracks: [(start: Double, length: Double)]

        fileprivate init(_ strip: StripWorkspace) {
            let (extent, tracks) = (strip.extent, strip.tracks)
            (self.extent, columns, self.tracks) = (extent, strip.columns, tracks)
            frames = zip(strip.columns, tracks).reduce(into: [:]) { frames, placed in
                let (column, track) = placed
                zip(column.members, column.rows(in: extent)).forEach { member, row in
                    frames[member] = CGRect(x: track.start, y: row.start, width: track.length, height: row.length).facing(extent.axis.edges.far)
                }
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.solves(rhs.columns, in: rhs.extent) }

        public func frames(from origin: CGPoint = .zero, at offset: Double) -> [WindowID: CGRect] {
            let (dx, dy) = extent.axis == .horizontal ? (origin.x - offset, origin.y) : (origin.x, origin.y - offset)
            return frames.mapValues { frame in frame.offsetBy(dx: dx, dy: dy) }
        }

        fileprivate func solves(_ columns: IdentifiedArrayOf<StripColumn<WindowID>>, in extent: StripExtent) -> Bool {
            self.extent == extent && self.columns.elementsEqual(columns) { solved, column in solved.width == column.width && solved.style == column.style && solved.heights == column.heights }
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

    public func geometry(reusing solved: Geometry? = nil) -> Geometry { solved.flatMap { solved in solved.solves(columns, in: extent) ? solved : nil } ?? Geometry(self) }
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
            direction.axis == axis ? columns.element(at: location.column + direction.sign)?.activeMember : columns[location.column].heights.keys.element(at: location.member + direction.sign)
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
        columns[id: column.id] == nil ? rearranging(activating: column.id) { columns in columns.insert(column, at: min(max(index ?? viewport.activeColumnIndex + 1, 0), columns.count)) } : self
    }

    package func destinationIndex(offsetBy offset: Int) -> Int { columns.clampedIndex(viewport.activeColumnIndex + min(max(-columns.count, offset), columns.count)) }

    public func movingActiveColumn(by offset: Int) -> Self {
        let source = viewport.activeColumnIndex
        let destination = destinationIndex(offsetBy: offset)
        return source == destination ? self : rearranging { columns in columns.insert(columns.remove(at: source), at: destination) }
    }

    // --- [MEMBERS]

    public func retaining(_ includes: (WindowID) -> Bool) -> Self {
        let retained = columns.map { column in column.retaining(includes) }
        let kept = IdentifiedArray(uniqueElements: retained.lazy.compactMap(\.self))
        let active = activeColumn.flatMap { column in kept.index(id: column.id) } ?? kept.clampedIndex(columns.prefix(viewport.activeColumnIndex).count { column in kept[id: column.id] != nil })
        return zip(columns, retained).allSatisfy { column, survivor in column.heights.count == survivor?.heights.count }
            ? self : Self(columns: kept, viewport: viewport, extent: extent).aligning(active, with: self)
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
                let offset = max(0, edge.sign)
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

private struct StripExtent: Hashable, Sendable {
    let size: CGSize
    let policy: StripLayoutPolicy

    init(size: CGSize, policy: StripLayoutPolicy) { (self.size, self.policy) = (size.isPositiveFinite ? size : .zero, policy) }

    var axis: LayoutAxis { policy.axis ?? LayoutAxis(splitting: CGRect(origin: .zero, size: size)) }
    var gap: Double { max(0, policy.gap ?? 0) }
    var columnGap: Double { max(0, policy.columnGap ?? gap) }
    var length: Double { size[keyPath: axis.length] }
    var breadth: Double { size[keyPath: axis.opposite.length] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection {
    fileprivate func omitting(_ excludes: (Element) -> Bool) -> [Element]? {
        firstIndex(where: excludes).map { omitted in self[..<omitted] + self[index(after: omitted)...].filter { element in !excludes(element) } }
    }
}

extension RandomAccessCollection where Index == Int { fileprivate func clampedIndex(_ index: Int) -> Int { Swift.min(Swift.max(index, startIndex), Swift.max(startIndex, endIndex - 1)) } }
