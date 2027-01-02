internal import Algorithms
public import CoreGraphics
private import Darwin
internal import Desktop
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialItem<ID: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    @Init(label: "_") public let id: ID
    public var isEnabled: Bool = true
    public var acceptsOnClick: Bool = false
    public var children: [Self?]?
    public var reach: CGFloat?
    public var parentPreference: CGFloat?

    public var hasSubmenu: Bool { children != nil }
}

extension RadialItem: Codable where ID: Codable {}

public struct RadialSector<ID: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    public let id: ID
    public let hasSubmenu: Bool
    let acceptsOnClick: Bool
    let reach: CGFloat?
    let parentPreference: CGFloat?
    public let angle: Double
    public let halfWidth: Double
    public let band: ClosedRange<Double>
    public let center: CGPoint
    public let children: [Self]
    public let isEnabled: Bool

    private init(
        _ item: RadialItem<ID>, angle: Double, halfWidth: Double, band: ClosedRange<Double>, winding: Double, submenu: RadialMenuStyle.SubmenuLayout, metrics: RadialMenuStyle.Metrics,
        excluded: Set<ID>
    ) {
        (id, hasSubmenu, acceptsOnClick, reach, parentPreference) = (item.id, item.hasSubmenu, item.acceptsOnClick, item.reach, item.parentPreference)
        (self.angle, self.halfWidth, self.band) = (angle, halfWidth, band)
        let radius = Double(metrics.radius(in: band))
        let edge = max(metrics.outerRadius, band.upperBound)
        let radians = angle * (.pi / 180)
        center = CGPoint(x: sin(radians) * radius, y: -cos(radians) * radius)
        let nested = item.children ?? []
        let width = band.upperBound - band.lowerBound
        let step: Double =
            switch submenu {
            case .sector: 2 * halfWidth / Double(max(1, nested.count))
            case .concentric: min(360 / Double(max(1, nested.count)), 2 * halfWidth * radius / max(1, radius + edge - band.lowerBound))
            }
        let sectors: [Self] = nested.indexed().compactMap { position, child in
            let offset = step * (Double(position) - Double(nested.count - 1) / 2)
            return child.flatMap { excluded.contains($0.id) ? nil : $0 }.map { child in
                Self(child, angle: angle + winding * offset, halfWidth: step / 2, band: edge...(edge + width), winding: winding, submenu: submenu, metrics: metrics, excluded: excluded)
            }
        }
        children = sectors
        isEnabled = item.isEnabled && (!item.hasSubmenu || sectors.contains(where: \.isEnabled))
    }

    static func ring(_ items: [RadialItem<ID>?], metrics: RadialMenuStyle.Metrics, submenu: RadialMenuStyle.SubmenuLayout, positions: (count: Int, index: (ID) -> Int)? = nil) -> [Self] {
        func identifiers(_ item: RadialItem<ID>) -> [ID] { [item.id] + (item.children ?? []).compactMap(\.self).flatMap(identifiers) }
        let counts = Dictionary(items.compactMap(\.self).flatMap(identifiers).map { ($0, 1) }, uniquingKeysWith: +)
        let excluded = Set(counts.filter { _, count in count > 1 }.keys)
        let count = positions?.count ?? items.count
        return items.indexed().compactMap { offset, item in
            item.flatMap { item in
                let index = positions?.index(item.id) ?? offset
                let sector = metrics.sector(at: index, count: count)
                return !excluded.contains(item.id) && (0..<max(0, count)).contains(index)
                    ? Self(item, angle: sector.angle, halfWidth: sector.halfWidth, band: sector.band, winding: sector.winding, submenu: submenu, metrics: metrics, excluded: excluded) : nil
            }
        }
    }

    var descendants: [Self] { children.flatMap { [$0] + $0.descendants } }

    func distance(to point: CGVector) -> CGFloat { hypot(point.dx - center.x, point.dy - center.y) }
}

extension RadialMenuSession {
    public struct Tracking: Hashable, Sendable {
        public enum Disposition: Hashable, Sendable {
            case pending
            case selected(ID?)
            case cancelled
        }

        public let roots: [RadialSector<ID>]
        public let allSectors: [RadialSector<ID>]
        public let metrics: RadialMenuStyle.Metrics
        public internal(set) var origin: CGPoint
        private let targeting: RadialMenuStyle.Targeting
        private let commit: RadialMenuStyle.Commit
        private let preference: CGFloat
        private var ancestors: [RadialSector<ID>] = []
        private var hasMoved = false
        private var magnificationStep: Int128 = 0
        public private(set) var selected: RadialSector<ID>?
        public private(set) var isLatched: Bool
        public private(set) var isCancelled = false
        public internal(set) var pointer: CGPoint
        public private(set) var accumulatedDelta = CGVector.zero
        public private(set) var ringIndex = 0
        public private(set) var maxVisitedRing = 0
        public private(set) var lastAngleDegrees: Double?
        public private(set) var unwrappedAngleDegrees: Double = 0

        public init(
            _ items: [RadialItem<ID>?], style: RadialMenuStyle = .init(), origin: CGPoint = .zero, pointer: CGPoint? = nil, isLatched: Bool = false, positions: (count: Int, index: (ID) -> Int)? = nil
        ) {
            roots = RadialSector.ring(items, metrics: style.metrics, submenu: style.submenu, positions: positions)
            allSectors = roots.flatMap { [$0] + $0.descendants }
            (metrics, targeting, commit) = (style.metrics, style.targeting, style.commit)
            preference = min(1, style.parentPreference.nonnegativeFinite ?? 0)
            (self.origin, self.pointer, self.isLatched) = (origin, pointer ?? origin, isLatched)
        }

        public var extent: CGFloat { allSectors.lazy.map(\.band.upperBound).max() ?? metrics.outerRadius }
        public var virtualPointer: CGPoint { CGPoint(x: origin.x + accumulatedDelta.dx, y: origin.y + accumulatedDelta.dy) }
        public var isCentered: Bool { !isCancelled && selected == nil && (accumulatedDelta == .zero || hypot(accumulatedDelta.dx, accumulatedDelta.dy) < metrics.commitRadius) }
        public var path: [ID] { ancestors.map(\.id) + [selected?.id].compactMap(\.self) }
        public var sectors: [RadialSector<ID>] { ancestors.isEmpty && selected?.hasSubmenu != true ? roots : roots + ancestors.flatMap(\.children) + (selected?.children ?? []) }
        private var reach: CGFloat { max(metrics.outerRadius, selected?.children.first?.band.upperBound ?? selected?.band.upperBound ?? 0) }
        private var level: [RadialSector<ID>] { isLatched && selected?.hasSubmenu == true ? selected?.children ?? [] : ancestors.last?.children ?? roots }

        // --- [INPUT]

        public mutating func receive(_ input: Input, at location: CGPoint? = nil, where permits: (ID) -> Bool = { _ in true }) -> Disposition {
            switch input {
            case .move(let delta): self = moving(to: location, by: delta)
            case .point(let point): self = pointing(at: point)
            case .stick(let position):
                let scale = reach / max(1, hypot(position.dx, position.dy))
                self = pointing(at: CGPoint(x: origin.x + position.dx * scale, y: origin.y + position.dy * scale))
            case .step(let offset): self = stepping(offset, where: permits)
            case .click: return click(at: location ?? pointer)
            case .release:
                self = moving(to: location)
                return release()
            case .activate(let id):
                switch selecting(id) {
                case let next? where next.selected?.hasSubmenu == true || permits(id): self = next
                case .some, nil: return .pending
                }
                return accept()
            case .confirm, .button(true): return accept()
            case .cancel: return .cancelled
            case .button(false), .scroll: return .pending
            }
            return .pending
        }

        mutating func release() -> Disposition {
            switch (isCancelled, hasMoved, commit) {
            case (true, _, _): return .cancelled
            case (false, false, .release(latchWithoutTravel: false)): return accept()
            case (false, true, _) where selected == nil: return commit == .release() && isCentered ? .selected(nil) : .cancelled
            case (false, true, .release) where selected?.acceptsOnClick != true: return accept()
            case (false, _, .release), (false, _, .click):
                isLatched = true
                return .pending
            }
        }

        mutating func click(at location: CGPoint) -> Disposition {
            switch hypot(location.x - origin.x, location.y - origin.y) {
            case ...reach:
                self = pointing(at: location)
                return accept()
            default: return .cancelled
            }
        }

        mutating func accept() -> Disposition {
            switch selected {
            case let sector? where sector.hasSubmenu:
                isLatched = true
                return .pending
            case let sector?: return .selected(sector.id)
            case nil: return isCentered ? .selected(nil) : .cancelled
            }
        }

        // --- [MOTION]

        public func moving(to location: CGPoint? = nil, by movement: CGVector? = nil) -> Self {
            let point = location ?? pointer
            let step = movement ?? CGVector(dx: point.x - pointer.x, dy: point.y - pointer.y)
            let travel = CGVector(dx: accumulatedDelta.dx + step.dx, dy: accumulatedDelta.dy + step.dy)
            return switch (movement, location) {
            case _ where step == .zero: self
            case (nil, .some) where isLatched: pointing(at: point)
            default: displaced(travel, to: point, within: targeting == .sector ? .infinity : reach)
            }
        }

        func pointing(at location: CGPoint) -> Self {
            let travel = CGVector(dx: location.x - origin.x, dy: location.y - origin.y)
            return displaced(travel, to: location, within: .infinity, absolute: true)
        }

        private func displaced(_ travel: CGVector, to location: CGPoint, within limit: CGFloat, absolute: Bool = false) -> Self {
            let length = hypot(travel.dx, travel.dy)
            let distance = Double(min(length, limit))
            let fraction = length > limit ? limit / length : 1
            let delta = CGVector(dx: travel.dx * fraction, dy: travel.dy * fraction)
            var next = self
            (next.pointer, next.accumulatedDelta, next.hasMoved) = (location, delta, hasMoved || travel != .zero || accumulatedDelta != .zero)
            switch distance {
            case _ where !location.isFinite || !length.isFinite: return self
            case ..<metrics.commitRadius where absolute:
                (next.isCancelled, next.ringIndex, next.maxVisitedRing, next.lastAngleDegrees) = (false, 0, 0, nil)
                return next.choosing(nil)
            case ..<metrics.cancelRadius where selected != nil:
                (next.isCancelled, next.ringIndex) = (true, 0)
                return next.choosing(nil)
            case ..<metrics.commitRadius where selected == nil:
                next.ringIndex = 0
                return next.choosing(nil)
            case ..<metrics.commitRadius: return next
            default:
                let angle = Self.degrees(of: delta)
                let turn = lastAngleDegrees.map { (angle - $0).remainder(dividingBy: 360) } ?? 0
                let ring = Int(exactly: (max(0, distance - metrics.innerRadius) / metrics.ringStepWidth).rounded(.towardZero)) ?? ringIndex
                let crossed = absolute || abs(turn) >= metrics.originCrossingDegrees
                next.lastAngleDegrees = angle
                next.unwrappedAngleDegrees += abs(turn) >= metrics.antiSpinCutoffDegrees ? 0 : turn
                let inward = ring < maxVisitedRing && !crossed && !isCancelled && selected != nil
                next.ringIndex = inward ? ringIndex : ring
                next.maxVisitedRing = crossed || isCancelled ? ring : max(maxVisitedRing, ring)
                next.isCancelled = false
                return inward && targeting == .sector && metrics.rings.isEmpty && ancestors.isEmpty ? next : next.choosing(target(at: delta))
            }
        }

        public func steering(by delta: CGVector = .zero, rings: Int = 0) -> Self {
            var next = offset(by: Int128(rings))
            switch Double(hypot(delta.dx, delta.dy)) {
            case metrics.swipeStepThreshold... where delta.isFinite:
                (next.accumulatedDelta, next.lastAngleDegrees, next.isCancelled, next.hasMoved) = (delta, Self.degrees(of: delta), false, true)
                return next.choosing(target(at: delta))
            default: return next
            }
        }

        public func magnifying(to scale: Double, maxSteps: Int) -> Self {
            let limit = Int128(max(1, maxSteps))
            let quotient = ((scale - 1) / metrics.magnifyStepThreshold).rounded(.towardZero)
            let step = scale.isFinite ? min(limit, max(-limit, Int128(exactly: quotient) ?? (quotient < 0 ? -limit : limit))) : magnificationStep
            var next = offset(by: step - magnificationStep)
            next.magnificationStep = step
            return next
        }

        private func offset(by delta: Int128, limit: Int = .max) -> Self {
            var next = self
            next.ringIndex = min(limit, Int(clamping: max(0, Int128(ringIndex) + delta)))
            next.maxVisitedRing = max(maxVisitedRing, next.ringIndex)
            return next
        }

        static func degrees(of vector: CGVector) -> Double {
            let degrees = Double(atan2(vector.dx, -vector.dy)) * (180 / .pi)
            return degrees < 0 ? degrees + 360 : degrees
        }

        // --- [SELECTION]

        func stepping(_ offset: Int, where isEligible: (ID) -> Bool = { _ in true }) -> Self {
            let enabled = level.filter { sector in sector.isEnabled && (sector.hasSubmenu || isEligible(sector.id)) }
            let current = enabled.firstIndex { $0.id == selected?.id }
            return RovingFocus.step(in: enabled.indices, current: current, offset: offset, boundary: .wrap).map { selecting(enabled[$0]) } ?? self
        }

        func stepping(rings delta: Int, limit: Int) -> Self {
            let next = selected == nil ? stepping(1) : self
            return next.offset(by: Int128(delta), limit: max(1, limit) - 1)
        }

        func stepping(toward heading: Double, hasCenter: Bool = false) -> Self {
            let gaps = level.lazy.filter(\.isEnabled).map { (sector: $0, turn: (heading - $0.angle).remainder(dividingBy: 360)) }
            switch gaps.first(where: { $0.sector.id == selected?.id })?.turn {
            case nil: return gaps.min { first, second in abs(first.turn) < abs(second.turn) }.map { selecting($0.sector) } ?? self
            case let turn? where hasCenter && abs(turn) >= metrics.originCrossingDegrees: return pointing(at: origin)
            case let turn?:
                let next = gaps.filter { abs($0.turn) < abs(turn) }.min { first, second in abs(turn - first.turn) < abs(turn - second.turn) }
                return next.map { selecting($0.sector) } ?? self
            }
        }

        func selecting(_ id: ID) -> Self? { sectors.first { $0.id == id && $0.isEnabled }.map(selecting) }

        private func selecting(_ sector: RadialSector<ID>) -> Self {
            var next = choosing(sector)
            (next.lastAngleDegrees, next.unwrappedAngleDegrees) = (sector.angle, sector.angle)
            (next.hasMoved, next.isCancelled) = (true, false)
            next.accumulatedDelta = CGVector(dx: sector.center.x, dy: sector.center.y)
            return next
        }

        private func target(at delta: CGVector) -> RadialSector<ID>? {
            let distance = hypot(delta.dx, delta.dy)
            let angle = Self.degrees(of: delta)
            func covers(_ sector: RadialSector<ID>) -> Bool { abs((angle - sector.angle).remainder(dividingBy: 360)) <= sector.halfWidth }
            let band = metrics.rings.isEmpty ? nil : metrics.rings.last { $0.radii.contains(Double(distance)) }?.radii
            let root = roots.first { (metrics.rings.isEmpty || $0.band == band) && covers($0) }
            switch targeting {
            case .sector:
                let child = (ancestors.isEmpty && selected?.hasSubmenu != true ? [] : sectors).last { sector in
                    sector.isEnabled && sector.band.lowerBound >= metrics.outerRadius && distance >= sector.band.lowerBound && covers(sector)
                }
                return child ?? root.flatMap { $0.isEnabled ? $0 : nil }
            case .nearest(let limit, let skipsDisabled):
                let nearest = distance >= metrics.deadzoneRadius ? self.nearest(to: delta, within: limit, band: band) : nil
                let offered = root.map { skipsDisabled || $0.isEnabled } ?? false
                return (nearest?.band.upperBound ?? 0) <= metrics.outerRadius && !offered ? nil : nearest
            }
        }

        private func choosing(_ sector: RadialSector<ID>?) -> Self {
            var result = self
            result.selected = sector
            switch sector {
            case let sector? where sector.id == selected?.id: return result
            case let sector? where selected?.children.contains(where: { $0.id == sector.id }) == true: result.ancestors += selected.map { [$0] } ?? []
            case let sector?:
                let parent = ancestors.firstIndex { parent in parent.children.contains { $0.id == sector.id } }
                result.ancestors = parent.map { Array(ancestors[...$0]) } ?? []
            case nil: result.ancestors = []
            }
            return result
        }

        private func nearest(to point: CGVector, within reach: CGFloat, band: ClosedRange<Double>?) -> RadialSector<ID>? {
            func closest(_ level: [RadialSector<ID>], within limit: CGFloat, in band: ClosedRange<Double>? = nil) -> RadialSector<ID>? {
                let offered = level.lazy.filter { $0.isEnabled && (band == nil || $0.band == band) && $0.distance(to: point) <= limit }
                return offered.min { first, second in first.distance(to: point) < second.distance(to: point) }
            }
            let root = closest(roots, within: reach, in: band)
            func preferred(_ parent: RadialSector<ID>?, over current: RadialSector<ID>?) -> RadialSector<ID>? {
                let child = parent.flatMap { parent in closest(parent.children, within: parent.reach?.nonnegativeFinite ?? reach) }
                let preference = min(1, parent?.parentPreference?.nonnegativeFinite ?? self.preference)
                let isHeld = current.flatMap { current in
                    child.map { child in current.distance(to: point) <= max(child.distance(to: point), preference * hypot(current.center.x - child.center.x, current.center.y - child.center.y)) }
                }
                return isHeld == true ? current : child ?? current
            }
            let ancestor = ancestors.reduce(root) { current, parent in preferred(parent, over: current) }
            return preferred(selected, over: ancestor)
        }
    }
}
