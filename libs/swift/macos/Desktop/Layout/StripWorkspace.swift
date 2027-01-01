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
        let entries = heights.elements
        switch entries.firstIndex(where: { !includes($0.key) }) {
        case nil: return entries.isEmpty ? nil : self
        case let omitted?:
            let kept = OrderedDictionary(uniqueKeysWithValues: chain(entries[..<omitted], entries[(omitted + 1)...].filter { includes($0.key) }))
            let active = activeMember.flatMap(kept.index(forKey:)) ?? kept.keys.clampedIndex(heights.keys.prefix(activeMemberIndex).count(where: kept.keys.contains))
            return kept.isEmpty ? nil : Self(id: id, style: style, width: width, heights: kept, activeMemberIndex: active)
        }
    }

    fileprivate func frames(along track: (start: Double, length: Double), in extent: StripExtent) -> some Sequence<(WindowID, CGRect)> {
        let rows: [(start: Double, length: Double)]? =
            switch style {
            case .tabbed: nil
            case .normal:
                heights.values.map { height in
                    SpanConstraint(preferred: height.resolved(in: extent.breadth, ratios: extent.policy.memberHeightRatios), min: extent.policy.minimumMemberHeight, max: extent.breadth)
                }.spans(in: extent.breadth, gap: extent.gap).stacked(gap: extent.gap)
            }
        let forward = extent.axis.edges.far
        return heights.keys.indexed().lazy.map { index, member in
            let row = rows?[index] ?? (start: 0, length: extent.breadth)
            return (member, CGRect(x: track.start, y: row.start, width: track.length, height: row.length).facing(forward))
        }
    }

    fileprivate mutating func activate(_ member: WindowID, height: ProportionalSize, at index: Int) { activeMemberIndex = heights.updateValue(height, forKey: member, insertingAt: index).index }
}

extension StripColumn {
    public init(
        members: some Sequence<WindowID>, heights: [WindowID: ProportionalSize] = [:], id: UUID = UUID(), style: Style = .normal, width: ProportionalSize = .fraction(ratio: 0.5),
        activeMemberIndex: Int = 0
    ) {
        let ordered = OrderedDictionary(members.lazy.map { member in (member, heights[member] ?? .fillRemaining) }, uniquingKeysWith: { first, _ in first })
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
        public let tracks: [(start: Double, length: Double)]

        fileprivate init(_ strip: StripWorkspace) {
            let (extent, tracks) = (strip.extent, strip.tracks)
            (self.extent, columns, self.tracks) = (extent, strip.columns, tracks)
            let placed = zip(strip.columns, tracks).lazy.flatMap { column, track in column.frames(along: track, in: extent) }
            frames = Dictionary(placed) { _, last in last }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.solves(rhs.columns, in: rhs.extent) }

        public func frame(for member: WindowID, from origin: CGPoint = .zero, at offset: Double) -> CGRect? {
            let shift = translation(from: origin, at: offset)
            return frames[member]?.offsetBy(dx: shift.dx, dy: shift.dy)
        }

        public func frames(from origin: CGPoint = .zero, at offset: Double) -> [WindowID: CGRect] {
            let shift = translation(from: origin, at: offset)
            return shift == .zero ? frames : frames.mapValues { frame in frame.offsetBy(dx: shift.dx, dy: shift.dy) }
        }

        private func translation(from origin: CGPoint, at offset: Double) -> CGVector {
            let shift = extent.axis.point(offset.isFinite ? offset : 0)
            return CGVector(dx: origin.x - shift.x, dy: origin.y - shift.y)
        }

        fileprivate func solves(_ columns: IdentifiedArrayOf<StripColumn<WindowID>>, in extent: StripExtent) -> Bool {
            self.extent == extent
                && (self.columns.elements.isTriviallyIdentical(to: columns.elements)
                    || self.columns.elementsEqual(columns) { solved, column in solved.width == column.width && solved.style == column.style && solved.heights == column.heights })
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
        self.viewport = StripViewport(
            activeColumnIndex: columns.clampedIndex(viewport.activeColumnIndex), offset: viewport.offset.isFinite ? viewport.offset : 0, velocity: viewport.velocity.isFinite ? viewport.velocity : 0)
        self.extent = extent
    }

    public var axis: LayoutAxis { extent.axis }
    public var viewportLength: Double { extent.length }
    public var activeColumn: StripColumn<WindowID>? { columns.element(at: viewport.activeColumnIndex) }
    public var activeMember: WindowID? { activeColumn?.activeMember }

    public var backgroundTabs: [WindowID: WindowID] {
        Dictionary(
            columns.lazy.filter { $0.style == .tabbed }.flatMap { column in
                let active = column.activeMember
                return column.heights.keys.lazy.compactMap { member in active.flatMap { $0 == member ? nil : (member, $0) } }
            }, uniquingKeysWith: { first, _ in first })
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

    // --- [LAYOUT] ----------------------------------------------------------------------

    public var tracks: [(start: Double, length: Double)] { extent.length > 0 ? columns.map { extent.width(for: $0.width) }.stacked(gap: extent.columnGap) : [] }

    private func track(at index: Int) -> (start: Double, length: Double)? {
        extent.length == 0
            ? nil
            : columns.element(at: index).map { column in
                let start = columns[..<index].reduce(0.0) { start, previous in start + (extent.width(for: previous.width) + extent.columnGap) }
                return (start, extent.width(for: column.width))
            }
    }

    private func matching(_ solved: Geometry?) -> Geometry? { solved.flatMap { $0.solves(columns, in: extent) ? $0 : nil } }
    public func geometry(reusing solved: Geometry? = nil) -> Geometry { matching(solved) ?? Geometry(self) }
    public func frames(from origin: CGPoint = .zero) -> [WindowID: CGRect] { geometry().frames(from: origin, at: viewport.offset) }

    // --- [VIEWPORT] --------------------------------------------------------------------

    public func fitted(to size: CGSize, policy: StripLayoutPolicy? = nil) -> Self {
        let fitted = StripExtent(size: size, policy: policy ?? extent.policy)
        return fitted == extent ? self : Self(columns: columns, viewport: viewport, extent: fitted).aligning(viewport.activeColumnIndex, with: self).focusingColumn()
    }

    public func following(_ projection: Self) -> Self? { projection.activeColumn.flatMap { column in columns.index(id: column.id) }.map { index in aligning(index, with: projection) } }
    public func scrolling(to viewport: StripViewport) -> Self { Self(columns: columns, viewport: viewport, extent: extent) }

    public func focusingColumn(_ index: Int? = nil, alignment: Alignment = .onOverflow) -> Self {
        let index = index ?? viewport.activeColumnIndex
        return track(at: index).map { track in
            let offset: Double =
                switch alignment {
                case .leading: track.start
                case .center: max(0, track.start - max(0, (extent.length - track.length) / 2))
                case .onOverflow: min(track.start, max(viewport.offset, track.start + track.length - extent.length))
                }
            return scrolling(to: StripViewport(activeColumnIndex: index, offset: offset))
        } ?? self
    }

    public func settling(velocity: Double, dynamics: StripDynamicsPolicy = StripDynamicsPolicy(), reusing solved: Geometry? = nil) -> Self {
        let velocity = velocity.isFinite ? velocity : 0
        let resting = viewport.offset + dynamics.deceleration.restingDisplacement(velocity)
        let tracks = matching(solved)?.tracks ?? self.tracks
        let next = tracks.partitioningIndex { $0.start >= resting }
        let nearest = next > 0 && (next == tracks.endIndex || resting - tracks[next - 1].start <= tracks[next].start - resting) ? next - 1 : next
        return tracks.element(at: nearest).map { track in scrolling(to: StripViewport(activeColumnIndex: nearest, offset: track.start, velocity: velocity)) } ?? self
    }

    private func aligning(_ index: Int, with other: Self) -> Self {
        let shift = other.track(at: other.viewport.activeColumnIndex).flatMap { previous in track(at: index).map { track in track.start - previous.start } } ?? 0
        return scrolling(to: StripViewport(activeColumnIndex: index, offset: other.viewport.offset + shift, velocity: other.viewport.velocity))
    }

    // --- [FOCUS] -----------------------------------------------------------------------

    public func focusing(_ member: WindowID) -> Self {
        switch location(of: member) {
        case let location? where columns[location.column].activeMemberIndex == location.member:
            scrolling(to: StripViewport(activeColumnIndex: location.column, offset: viewport.offset, velocity: viewport.velocity))
        case let location?: rearranging(activating: columns[location.column].id) { columns in columns[location.column].activeMemberIndex = location.member }
        case nil: self
        }
    }

    public func neighbor(of member: WindowID? = nil, toward direction: Direction) -> WindowID? {
        (member ?? activeMember).flatMap(location).flatMap { location in
            direction.axis == axis ? columns.element(at: location.column + direction.sign)?.activeMember : columns[location.column].heights.keys.element(at: location.member + direction.sign)
        }
    }

    // --- [COLUMNS] ---------------------------------------------------------------------

    public func cyclingColumnWidth(presets: [ProportionalSize]) -> Self {
        activeColumn.flatMap { column in presets.firstIndex(of: column.width).map { index in presets[(index + 1) % presets.count] } ?? presets.first }.map(resizingActiveColumn(to:)) ?? self
    }

    public func resizingActiveColumn(to width: ProportionalSize) -> Self { activeColumn?.width == width ? self : editingActiveColumn { column in column.width = width } }

    public func togglingActiveColumnTabbed() -> Self { editingActiveColumn { column in column.style = column.style == .normal ? .tabbed : .normal } }

    public func insertingColumn(_ column: StripColumn<WindowID>, at index: Int? = nil) -> Self {
        columns[id: column.id] == nil ? rearranging(activating: column.id) { columns in columns.insert(column, at: min(max(index ?? viewport.activeColumnIndex + 1, 0), columns.count)) } : self
    }

    public func destinationIndex(offsetBy offset: Int) -> Int { columns.clampedIndex(viewport.activeColumnIndex + min(max(-columns.count, offset), columns.count)) }

    public func movingActiveColumn(by offset: Int) -> Self {
        let source = viewport.activeColumnIndex
        let destination = destinationIndex(offsetBy: offset)
        return source == destination ? self : rearranging { columns in columns.insert(columns.remove(at: source), at: destination) }
    }

    // --- [MEMBERS] ---------------------------------------------------------------------

    public func retaining(_ includes: (WindowID) -> Bool) -> Self { filteringColumns { $0.retaining(includes) } }

    private func filteringColumns(_ filter: (StripColumn<WindowID>) -> StripColumn<WindowID>?) -> Self {
        let changed = columns.indexed().firstNonNil { index, column -> (Int, StripColumn<WindowID>?)? in
            let survivor = filter(column)
            return column.heights.count == survivor?.heights.count ? nil : (index, survivor)
        }
        switch changed {
        case nil: return self
        case (let index, let survivor)?:
            let suffix = columns[index...].indexed().compactMap { position, column in position == index ? survivor : filter(column) }
            let kept = IdentifiedArray(uniqueElements: chain(columns[..<index], suffix))
            let active = activeColumn.flatMap { kept.index(id: $0.id) } ?? kept.clampedIndex(columns.prefix(viewport.activeColumnIndex).count { kept[id: $0.id] != nil })
            return Self(columns: kept, viewport: viewport, extent: extent).aligning(active, with: self)
        }
    }

    public func moving(_ source: WindowID, past target: WindowID) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let from?, let to?) where from.column != to.column: focusing(source).movingActiveColumn(by: to.column - from.column)
        case (let from?, let to?) where from.member != to.member:
            rearranging(activating: columns[to.column].id) { next in
                next[to.column].heights.moveSubrange(from.member...from.member, to: to.member + (from.member < to.member ? 1 : 0))
                next[to.column].activeMemberIndex = to.member
            }
        case (_, _): self
        }
    }

    public func swapping(_ source: WindowID, with target: WindowID) -> Self {
        switch (location(of: source), location(of: target)) {
        case (let from?, let to?) where from.column == to.column && from.member != to.member:
            rearranging(activating: columns[to.column].id) { next in
                next[to.column].heights.swapAt(from.member, to.member)
                next[to.column].heights.values.swapAt(from.member, to.member)
                next[to.column].activeMemberIndex = to.member
            }
        case (let from?, let to?) where columns[from.column].heights[target] == nil && columns[to.column].heights[source] == nil:
            rearranging(activating: columns[to.column].id) { next in
                next[from.column].heights.replaceElement(at: from.member, withKey: target, value: columns[from.column].heights.values[from.member])
                next[to.column].heights.replaceElement(at: to.member, withKey: source, value: columns[to.column].heights.values[to.member])
                next[to.column].activeMemberIndex = to.member
            }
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
        switch (activeColumn, location(of: member)) {
        case (let receiver?, let source?) where receiver.heights[member] == nil:
            let height = columns[source.column].heights.values[source.member]
            let remaining = filteringColumns { column in column.id == receiver.id ? column : column.retaining { $0 != member } }
            return remaining.editingActiveColumn { column in column.activate(member, height: height, at: column.heights.count) }
        case (_, _): return self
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
    let axis: LayoutAxis
    let length: Double
    let breadth: Double
    let policy: StripLayoutPolicy

    init(size: CGSize, policy: StripLayoutPolicy) {
        let size = size.isPositiveFinite ? size : .zero
        let axis = policy.axis ?? LayoutAxis(splitting: CGRect(origin: .zero, size: size))
        (self.axis, self.policy) = (axis, policy)
        (length, breadth) = (size[keyPath: axis.length], size[keyPath: axis.opposite.length])
    }

    var gap: Double { policy.gap.map { $0.isFinite ? max(0, $0) : 0 } ?? 0 }
    var columnGap: Double { policy.columnGap.map { $0.isFinite ? max(0, $0) : gap } ?? gap }

    func width(for size: ProportionalSize) -> Double {
        let width = size.resolved(in: max(0, length - columnGap), ratios: policy.columnWidthRatios) ?? length
        return max(policy.minimumColumnWidth.isFinite ? max(0, policy.minimumColumnWidth) : 0, width)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RandomAccessCollection where Index == Int { fileprivate func clampedIndex(_ index: Int) -> Int { Swift.min(Swift.max(index, startIndex), Swift.max(startIndex, endIndex - 1)) } }
