internal import Algorithms
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import Keyboard
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

struct RadialSector: Identifiable, Hashable, Sendable {
    let slot: Int
    let placement: DesktopPolicy.RadialPlacement
    let angle: Double
    let halfWidth: Double
    let band: ClosedRange<Double>

    var id: Int { placement.id }

    var children: [Self] {
        let children = placement.children
        let width = 2 * halfWidth / Double(max(1, children.count))
        let outer = band.upperBound...(2 * band.upperBound - band.lowerBound)
        return children.indexed().compactMap { index, child in
            child.map { child in Self(slot: index, placement: child, angle: angle - halfWidth + width * (Double(index) + 0.5), halfWidth: width / 2, band: outer) }
        }
    }

    fileprivate var family: [Self] { [self] + children.flatMap(\.family) }

    static func slot(_ index: Int, count: Int, metrics: RadialMetrics, placement: DesktopPolicy.RadialPlacement? = nil) -> Self {
        let sector = metrics.sector(at: index, count: count)
        return Self(slot: index, placement: placement ?? .slot(index), angle: sector.angle, halfWidth: sector.halfWidth, band: metrics.innerRadius...metrics.outerRadius)
    }

    static func ring(_ placements: [DesktopPolicy.RadialPlacement?], metrics: RadialMetrics) -> [Self] {
        placements.indexed().compactMap { index, placement in placement.map { slot(index, count: placements.count, metrics: metrics, placement: $0) } }
    }

    func center(from origin: CGPoint) -> CGPoint {
        let (radius, turn) = (band.lowerBound + (band.upperBound - band.lowerBound) / 2, angle * (.pi / 180))
        return CGPoint(x: origin.x + sin(turn) * radius, y: origin.y - cos(turn) * radius)
    }
}

struct RadialMenuPresentation: Equatable, Sendable {
    let invocation: UUID
    let display: Display
    let state: RadialState
    let metrics: RadialMetrics
    let sectors: [RadialSector]
    let commands: [Int: WindowCommand]
    let selectedID: Int?
    let selection: WindowCommand?
    let canAdvance: Bool
    let isLatched: Bool
    var canvasSize: CGSize?
}

struct RadialSession: Editable, Equatable, Sendable {
    let invocation: UUID
    let target: WindowSnapshot?
    let display: Display
    let roots: [RadialSector]
    let uniqueIDs: Set<Int>
    let metrics: RadialMetrics
    var state: RadialState
    var pointer: CGPoint
    var modifiers: Set<Modifier>
    var cycles: CycleProgress<String, WindowCommand, UUID>
    var path: [Int] = []
    var isLatched = false

    var isCentered: Bool { path.isEmpty && state.currentSlot == nil && !state.cancelled }
    private var levels: [[RadialSector]] { path.reductions(roots) { level, id in level.first { sector in sector.id == id }?.children ?? [] }.filter { !$0.isEmpty } }
    var reach: Double { levels.last?.first?.band.upperBound ?? metrics.commitRadius }
    var opensFolder: Bool { path.last.map { id in levels.joined().contains { sector in sector.id == id && !sector.placement.children.isEmpty } } == true }

    private var isNested: Bool { roots.contains { sector in !sector.placement.children.isEmpty } }

    // --- [STEERING]

    func moving(to location: CGPoint?, by movement: CGVector? = nil) -> Self {
        let point = location ?? pointer
        let step = movement ?? CGVector(dx: point.x - pointer.x, dy: point.y - pointer.y)
        let next = isLatched ? pointing(at: point) : reaching(state.moving(to: point, by: step, within: isNested ? reach : .infinity, metrics: metrics).state)
        return next.with { $0.pointer = point }
    }

    func pointing(at location: CGPoint) -> Self { reaching(RadialState(origin: state.origin, slotCount: state.slotCount, pointer: state.origin).moving(to: location, metrics: metrics).state) }

    func steering(_ kind: TrackpadGestureEvent.Kind, maxRings: Int) -> Self {
        switch kind {
        case .swipe(let direction, _): reaching(state.steering(by: direction.displacement(metrics.swipeStepThreshold), metrics: metrics))
        case .pinch(let scale, _): reaching(state.magnifying(to: scale, maxRings: maxRings, metrics: metrics))
        case .rotation: self
        }
    }

    func stepping(_ order: SortOrder, among eligible: (Int) -> Bool) -> Self {
        let siblings = (levels.last { level in level.contains { sector in sector.id == path.last } } ?? roots).filter { sector in eligible(sector.id) || !sector.placement.children.isEmpty }
        let current = siblings.firstIndex { $0.id == path.last }
        return RovingFocus.step(in: siblings.indices, current: current, offset: order == .forward ? 1 : -1, boundary: .wrap).map { index in pointing(at: siblings[index].center(from: state.origin)) }
            ?? self
    }

    func selecting(_ id: Int) -> Self? {
        levels.joined().first { sector in sector.id == id }.flatMap { sector in
            let next = pointing(at: sector.center(from: state.origin))
            return next.path.last == id ? next : nil
        }
    }

    private func reaching(_ next: RadialState) -> Self {
        with { session in
            session.state = next
            session.path =
                switch next.currentSlot {
                case _ where next.cancelled: []
                case _ where isNested: Self.path(among: roots, open: path[...], at: next, metrics: metrics)
                case let slot?: roots.first { $0.slot == slot }.map { [$0.id] } ?? []
                case nil: []
                }
        }
    }

    private static func path(among level: [RadialSector], open: ArraySlice<Int>, at state: RadialState, metrics: RadialMetrics) -> [Int] {
        let folder = open.first.flatMap { id in level.first { sector in sector.id == id } }
        let children = folder?.children ?? []
        let (reach, preference) = folder?.placement.reach ?? (.infinity, 0)
        let points = { (sectors: [RadialSector]) in sectors.map { sector in (id: sector.id, center: sector.center(from: state.origin)) } }
        let chosen = state.nearest(among: points(level), children: points(children), of: folder?.id, within: reach, rootPreference: preference, metrics: metrics)
        return switch (chosen, folder) {
        case (let id?, let folder?) where children.contains { $0.id == id }: [folder.id] + path(among: children, open: open.dropFirst(), at: state, metrics: metrics)
        case (let id?, _): [id]
        case (nil, _): []
        }
    }

    // --- [SELECTION]

    func command(for id: Int?, in policy: DesktopPolicy) -> WindowCommand? {
        let command =
            switch id {
            case let id?: uniqueIDs.contains(id) ? policy.radialSlotCommands[id] : nil
            case nil: isCentered ? policy.radialCenterCommand : nil
            }
        return command.flatMap { command in target != nil || !command.requiresTargetWindow(shiftHeld: modifiers.contains(.shift)) ? command : nil }
    }

    func choice(in policy: DesktopPolicy, advancing: Bool = false) -> CommandSelection? {
        state.cancelled
            ? nil
            : command(for: path.last, in: policy).flatMap { command in
                let shifted = modifiers.contains(.shift)
                let choice = CommandSelection(command, shiftHeld: shifted, ring: state.ringIndex, from: cycles)
                return advancing ? choice.flatMap { current in current.advances ? CommandSelection(command, shiftHeld: shifted, cycling: .advance, from: current.progress) : nil } : choice
            }
    }

    func advancing(in policy: DesktopPolicy) -> Self {
        choice(in: policy, advancing: true).map { advanced in state.ringIndex == 0 ? with { $0.cycles = advanced.progress } : with { $0.state = state.steering(rings: 1, metrics: metrics) } } ?? self
    }

    func presentation(in policy: DesktopPolicy, canvasSize: CGSize? = nil) -> RadialMenuPresentation {
        let choice = choice(in: policy)
        let sectors = levels.flatMap(\.self)
        let commands = sectors.compactMap { sector in command(for: sector.id, in: policy).map { command in (sector.id, command) } }
        return RadialMenuPresentation(
            invocation: invocation, display: display, state: state, metrics: metrics, sectors: sectors, commands: Dictionary(commands) { first, _ in first }, selectedID: path.last,
            selection: choice?.command, canAdvance: choice?.advances == true, isLatched: isLatched, canvasSize: canvasSize)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopPolicy {
    var radialSectors: [RadialSector] { radialRoots.flatMap(\.family) }

    fileprivate var radialRoots: [RadialSector] {
        switch radialPlacements {
        case let placements?: RadialSector.ring(placements, metrics: radialMetrics)
        case nil: radialSlotCommands.keys.filter { $0 >= 0 && $0 < radialSlotCount }.sorted().map { RadialSector.slot($0, count: radialSlotCount, metrics: radialMetrics) }
        }
    }
}

extension DesktopPolicy.RadialPlacement {
    var id: Int {
        switch self {
        case .slot(let id), .folder(let id, _, _, _): id
        }
    }

    fileprivate var children: [Self?] {
        switch self {
        case .slot: []
        case .folder(_, let children, _, _): children
        }
    }

    fileprivate var reach: (distance: CGFloat, rootPreference: CGFloat) {
        switch self {
        case .slot: (.infinity, 0)
        case .folder(_, _, let reach, let preference): (reach.isFinite ? max(0, reach) : 0, preference.isFinite ? min(1, max(0, preference)) : 0)
        }
    }

    fileprivate var flattened: [Int] { [id] + children.compactMap(\.self).flatMap(\.flattened) }
}

extension DesktopState {

    // --- [STEERING]

    mutating func steerRadial(_ input: RadialInput) -> [DesktopEffect] {
        switch (input.action, interactionMode[case: \.radial]) {
        case (.open(let target, _), _): openRadial(input, on: target.flatMap(current))
        case (let action, let session?) where session.invocation == input.invocation: steer(session.with { session in session.modifiers = input.modifiers }, by: action, at: input.location)
        default: []
        }
    }

    private mutating func steer(_ session: RadialSession, by action: RadialInput.Action, at location: CGPoint?) -> [DesktopEffect] {
        switch action {
        case .open: []
        case .move(let movement): show(.radial(session.moving(to: location, by: movement)))
        case .release: release(session.moving(to: location))
        case .click: click(session, at: location ?? session.pointer)
        case .advance: show(.radial(session.advancing(in: policy)))
        case .step(let order): show(.radial(session.stepping(order) { id in session.command(for: id, in: policy) != nil }))
        case .activate(let id?) where session.command(for: id, in: policy) == nil: []
        case .activate(let id?): session.selecting(id).map { choice in commitRadial(choice) } ?? []
        case .activate(nil): commitRadial(session)
        case .cancel: exitInteractionMode()
        }
    }

    mutating func steerRadial(_ session: RadialSession, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch gesture.phase {
        case .began, .changed: show(.radial(session.steering(gesture.kind, maxRings: settings.input.multitouch.maximumPinchRing)))
        case .ended: commitRadial(session)
        case .cancelled: exitInteractionMode()
        }
    }

    // --- [LIFECYCLE]

    private mutating func openRadial(_ input: RadialInput, on target: WindowSnapshot?) -> [DesktopEffect] {
        switch (input.location, input.location.flatMap(display(containing:))) {
        case (let location?, let display?) where !display.isRetired:
            let metrics = policy.radialMetrics
            let roots = policy.radialRoots
            let occurrences = Dictionary(roots.flatMap(\.placement.flattened).map { ($0, 1) }, uniquingKeysWith: +)
            let origin = policy.lockRadialMenuToCenter ? display.center : metrics.origin(for: location, in: display.bounds, fitting: radialExtents[display.id] ?? .zero)
            let teardown = exitInteractionMode()
            interactionMode = .radial(
                RadialSession(
                    invocation: input.invocation, target: target, display: display, roots: roots, uniqueIDs: Set(occurrences.filter { _, count in count == 1 }.keys), metrics: metrics,
                    state: RadialState(origin: origin, slotCount: policy.radialPlacements?.count ?? policy.radialSlotCount, pointer: location), pointer: location, modifiers: input.modifiers,
                    cycles: target.flatMap { window in managed[window.id]?.cycle } ?? .init()))
            return teardown
        default: return []
        }
    }

    private mutating func release(_ session: RadialSession) -> [DesktopEffect] {
        switch (session.state.release(acceptingOnClick: policy.radialCommit == .click), policy.radialCommit) {
        case (.latched, .release(latchWithoutTravel: false)), (.slot, _): commitRadial(session)
        case (.latched, _): show(.radial(session.with { $0.isLatched = true }))
        case (.cancelled, .release(latchWithoutTravel: false)) where session.isCentered: commitRadial(session)
        case (.cancelled, _): exitInteractionMode()
        }
    }

    private mutating func click(_ session: RadialSession, at location: CGPoint) -> [DesktopEffect] {
        let chosen = session.pointing(at: location)
        let distance = hypot(location.x - session.state.origin.x, location.y - session.state.origin.y)
        return distance > session.reach ? exitInteractionMode() : chosen.opensFolder ? show(.radial(chosen)) : commitRadial(chosen)
    }

    private mutating func commitRadial(_ session: RadialSession) -> [DesktopEffect] {
        let recipient = session.target.flatMap(current)
        let accepts = !session.display.isRetired && display(id: session.display.id) == session.display && (session.target == nil || recipient != nil)
        interactionMode = .idle
        return accepts ? session.choice(in: policy).map { choice in perform(choice, on: recipient) } ?? [] : []
    }

    // --- [OVERLAY]

    func radialOverlay(_ session: RadialSession) -> (panel: DesktopOverlays.Panel?, preview: ZonePreviewSnapshot?) {
        let menu = session.presentation(in: policy, canvasSize: radialExtents[session.display.id])
        switch menu.selection {
        case .place(let placement):
            let preview = session.target.flatMap(current).flatMap { window in
                let display = display(for: window)
                let frame = placement == .undo ? managed[window.id]?.history?.undoFrame : display.flatMap { solution(for: placement, window: window, on: $0)?.frame }
                return frame.flatMap { frame in
                    let destination = placement == .undo ? displays.display(holding: frame, preferring: window.displayID) ?? display : display
                    return destination.map { target in
                        ZonePreviewSnapshot(on: target, zoneRects: [frame], activeIndices: [0], window: window).with { snapshot in
                            snapshot.displays = displays
                            snapshot.cursor = session.state.virtualPointer
                        }
                    }
                }
            }
            return (.radial(menu), preview)
        case nil where session.state.cancelled || policy.hideOnNoSelection: return (nil, nil)
        default: return (.radial(menu), nil)
        }
    }
}
