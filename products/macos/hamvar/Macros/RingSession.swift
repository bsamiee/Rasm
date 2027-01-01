internal import AppKit
internal import CasePaths
internal import CoreGraphics
internal import Desktop
private import Dispatch
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Observation
internal import Pointer
internal import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class RingSession {
    private nonisolated struct Capture: Sendable {
        var opening: ActionContext?
        var pressed: Set<InputSource> = []
        var pending: [NormalizedInput] = []

        mutating func consume(_ input: NormalizedInput) -> Bool {
            let key = InputSource(input)
            switch (input.trigger, input.edge) {
            case (_, .up), (_, .cancel): return pressed.remove(key) != nil || (opening != nil && input.trigger.is(\.wheel))
            case _ where opening == nil: return false
            case (.movement, _), (.wheel, _): return true
            case (.keyCode(Key.Special.escape.codes.key), .down), (.button(.left), .down), (.button(.right), .down):
                pressed.insert(key)
                return true
            case (_, .down) where opening?.trigger == input.trigger && opening?.device == input.device:
                pressed.insert(key)
                return true
            default: return false
            }
        }
    }

    private nonisolated let capture = Mutex(Capture())
    @ObservationIgnored private let pointer = PointerLock(events: .owner)
    @ObservationIgnored private lazy var panel = SurfacePanel<Overlay>(profile: .hudOverlay(), theme: .panel, transitionConfiguration: .init(openDuration: 0.15, closeDuration: 0.15, anchor: .center))
    @ObservationIgnored private weak var session: Session?
    @ObservationIgnored private var invocation: RadialMenu<UUID>.Invocation?
    @ObservationIgnored private var context = ActionContext()
    @ObservationIgnored private var state = RadialState(origin: .zero)
    @ObservationIgnored private var drag: (source: InputSource, slot: UUID, start: Double, distance: Double)?
    @ObservationIgnored private var latched = false
    @ObservationIgnored private var wheel: InputSource?
    @ObservationIgnored private var positions: [UUID: CGPoint] = [:]
    @ObservationIgnored private var candidates: [UUID?: [(id: UUID, center: CGPoint)]] = [:]
    @ObservationIgnored private var slots: [UUID: Ring.Slot] = [:]
    @ObservationIgnored private var threshold = 0.0
    @ObservationIgnored private var settlement: Task<Bool, Never>?
    @ObservationIgnored private var interruption = UUID()
    private var metrics = RadialMetrics.standard
    private var roots: [Ring.Slot] = []
    private var folder: Ring.Slot?
    private var selected: Ring.Slot?
    private var levels: RingLevels?
    private(set) var presented = false

    private static let step = 82.0
    private static let radius = 24.0
    private static let reach = 162.5

    private var size: CGSize {
        let diameter = 2 * (Self.step * 2 + Self.radius * 2)
        return CGSize(width: diameter, height: diameter)
    }

    func interrupt() {
        interruption = UUID()
        end(reverting: true)
        capture.withLock { $0 = Capture() }
        session = nil
    }

    func finishEditing(_ target: ActionValue.Level? = nil) async throws(ActionError) {
        let current = interruption
        switch target {
        case let target? where levels?.values[target] != nil: end(reverting: true)
        default: break
        }
        _ = await settlement?.value
        try ActionError.require(current == interruption && !Task.isCancelled, .cancelled)
    }

    nonisolated func intercept(_ input: NormalizedInput) -> Bool {
        capture.withLock { capture in
            let consumed = capture.consume(input)
            switch capture.opening {
            case let event? where consumed:
                capture.pending.append(input)
                switch capture.pending.count {
                case 1: DispatchQueue.main.async { [weak self] in self?.drain(event.press) }
                default: break
                }
            default: break
            }
            return consumed
        }
    }

    private func drain(_ press: UUID) {
        let batch = capture.withLock { $0.opening?.press == press ? exchange(&$0.pending, with: []) : [] }
        batch.lazy.prefix { _ in self.presented && self.context.press == press }.forEach(steer)
    }

    func receive(_ event: ActionContext, in session: Session, application: String?) async throws(ActionError) {
        switch event.edge {
        case .cancel where event.press == context.press: end(reverting: true)
        case .up where presented && event.press == context.press && !latched:
            drain(event.press)
            let click = selected?.content[case: \.value]?.acceptsOnClick == true
            switch presented && !latched ? state.release(acceptingOnClick: click) : nil {
            case nil: break
            case .latched: latched = true
            case .cancelled: end(reverting: true)
            case .slot: accept()
            }
        case .down where presented, .pulse where presented: end(reverting: true)
        case .down, .pulse:
            let previous = context.press
            try await finishEditing()
            try ActionError.require(previous == context.press, .cancelled)
            try open(event, in: session, application: application)
        default: ()
        }
    }

    private func open(_ event: ActionContext, in session: Session, application: String?) throws(ActionError) {
        let ring = session.store.preferences.macros.ring
        self.session = session
        roots = ring.resolved(for: application)
        let choices = roots + roots.flatMap { $0.content.children ?? [] }
        slots = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let adjustments = slots.compactMapValues { $0.content[case: \.value] }
        threshold = session.store.preferences.input.timing.dragDistance
        context = event
        latched = event.edge == .pulse
        state = RadialState(origin: .zero, slotCount: roots.count)
        metrics = RadialMetrics(outerRadius: Self.step, innerRadius: ring.center, deadzoneRadius: ring.center, commitRadius: ring.center, cancelRadius: ring.center, cardinalBiasDegrees: 0)
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.screen(at: cursor)
        let center = screen.map { metrics.origin(for: cursor, in: $0.visibleFrame, fitting: size) } ?? cursor
        let layout = RadialLayout(radius: Self.step, metrics: metrics)
        positions = Dictionary(
            roots.enumerated().flatMap { index, slot in
                let sector = metrics.sector(at: index, count: roots.count)
                let arc = RadialLayout(radius: Self.step * 2, angle: .degrees(sector.angle), spacing: .degrees(sector.halfWidth))
                let nested = slot.content.children ?? []
                let root = layout.offset(at: index, count: roots.count)
                return [(slot.id, root)] + nested.enumerated().map { ($0.element.id, arc.offset(at: $0.offset, count: nested.count)) }
            }, uniquingKeysWith: { first, _ in first }
        ).mapValues { CGPoint(x: $0.width, y: $0.height) }
        let cancel: @MainActor () -> Void = { [weak self] in
            switch self {
            case let menu? where menu.context.press == event.press: menu.end(reverting: true)
            default: break
            }
        }
        let levels = RingLevels(Set(adjustments.values.map(\.target)), screen: screen, in: session, cancel: cancel)
        self.levels = levels
        slots = slots.filter { enabled($0.value) }
        @MainActor func targets(_ items: [Ring.Slot]) -> [(id: UUID, center: CGPoint)] { items.compactMap { slot in slots[slot.id] == nil ? nil : positions[slot.id].map { (slot.id, $0) } } }
        candidates = Dictionary(roots.compactMap { slot in slot.content.children.map { (Optional(slot.id), targets($0)) } }, uniquingKeysWith: { first, _ in first })
        candidates[nil] = targets(roots)
        invocation = RadialMenu<UUID>.Invocation { id in adjustments[id].flatMap(levels.editor) }
        panel.onDismiss = { _ in cancel() }
        do throws(ActionError) {
            try ActionError.require(panel.show(at: .cursor(at: center), size: size, referenceScreen: screen, content: { Overlay(menu: self, levels: levels) }), .unavailable(.ring))
            let acquired = pointer.lock(window: panel.panelWindow, onDelta: { _, _ in }, onRelease: { _ in cancel() })
            try ActionError.require(acquired, .pointerLock(pointer.lastReleaseReason))
            presented = true
            capture.withLock { $0.opening = event }
        } catch {
            end(reverting: true)
            throw error
        }
    }

    private func enabled(_ slot: Ring.Slot) -> Bool {
        switch slot.content {
        case .empty, .action(.ring): false
        case .value(let value): levels?.values[value.target] != nil
        case .folder(_, let children): children.contains(where: enabled)
        case .action(.sequence(let id)): session?.store.preferences.macros.entries[id: id] != nil
        case .action: true
        }
    }

    private func move(_ delta: SIMD2<Double>) {
        let movement = CGVector(dx: delta.x, dy: delta.y)
        state = state.moving(to: .zero, by: movement, within: Self.step * 2, metrics: metrics).state
        let id = state.nearest(among: candidates[nil, default: []], children: folder.flatMap { candidates[$0.id] } ?? [], of: folder?.id, within: Self.reach, rootPreference: 0.3, metrics: metrics)
        switch id {
        case selected?.id: break
        default:
            selected = id.flatMap { slots[$0] }
            switch selected?.content {
            case .folder: folder = selected
            case _ where folder?.content.children?.contains(where: { $0.id == id }) != true: folder = nil
            default: break
            }
        }
    }

    private func steer(_ input: NormalizedInput) {
        switch (input.trigger, input.edge) {
        case (_, .down) where input.trigger == context.trigger && input.device == context.device: end(reverting: true)
        case (.keyCode, .down), (.button(.right), .down), (_, .cancel): end(reverting: true)
        case (.button(.left), .down) where drag == nil:
            switch selected.flatMap({ slot in slot.content[case: \.value].flatMap { levels?.values[$0.target] }.map { (slot.id, $0) } }) {
            case (let slot, let value)?: drag = (InputSource(input), slot, value, 0)
            case nil: accept()
            }
        case (.button(.left), .up) where drag?.source == InputSource(input):
            drag = nil
            switch selected?.content[case: \.value] {
            case let value? where latched || value.acceptsOnClick: accept()
            default: break
            }
        case (.movement, _) where input.delta.x.isFinite && input.delta.y.isFinite:
            switch drag {
            case let current?:
                let distance = current.distance + input.delta.x
                drag?.distance = distance
                let delta = max(0, abs(distance) - threshold) / (Self.step * 2)
                invocation?.adjust(
                    current.slot, onCancel: { end(reverting: true) },
                    to: { value, scale in
                        switch delta {
                        case 0: value == current.start ? nil : current.start
                        default: scale.snap(scale.value(at: scale.fraction(of: current.start) + (distance < 0 ? -delta : delta)))
                        }
                    })
            case nil where wheel == nil: move(input.delta)
            default: break
            }
        case (.wheel, .up) where wheel == InputSource(input): wheel = nil
        case (.wheel(let axis), .down), (.wheel(let axis), .change), (.wheel(let axis), .pulse):
            let source = InputSource(input)
            let delta = axis == .vertical ? input.delta.y : input.delta.x
            switch selected {
            case let slot? where slot.content.is(\.value) && drag == nil && (wheel == nil || wheel == source) && delta.isFinite && delta != 0:
                wheel = input.edge == .pulse ? nil : source
                invocation?.adjust(slot.id, onCancel: { end(reverting: true) }, to: { value, scale in scale.neighbor(of: value, by: delta > 0 ? 1 : -1) })
            default: break
            }
        default: break
        }
    }

    private func accept() {
        switch selected?.content {
        case .action, .value: end(reverting: false)
        case .folder: latched = true
        default: end(reverting: true)
        }
    }

    private func end(reverting: Bool) {
        switch invocation.take() {
        case nil: return
        case let active?:
            capture.withLock { state in
                state.opening = nil
                state.pending.removeAll()
            }
            let result = active.end(reverting: reverting)
            let chosen = selected
            settlement = levels?.end(reverting: result != .accepted)
            wheel = nil
            pointer.unlock()
            panel.dismiss()
            (presented, selected, folder, drag, levels) = (false, nil, nil, nil, nil)
            switch (result, chosen?.content, session) {
            case (.accepted, .action(let action), let session?):
                Task { [weak self, weak session, context, settlement, interruption] in
                    let accepted = await settlement?.value
                    switch session {
                    case let session? where accepted == true && self?.interruption == interruption:
                        let pulse = ActionContext(target: context.target, location: context.location, modifiers: context.modifiers, device: context.device)
                        do { try await session.actions.perform(action, in: pulse) } catch { session.report(error) }
                    default: break
                    }
                }
            default: ()
            }
        }
    }

    private struct Overlay: View {
        let menu: RingSession
        let levels: RingLevels

        var body: some View {
            ZStack {
                Circle().fill(.regularMaterial).frame(width: menu.metrics.deadzoneRadius * 2)
                ForEach(menu.roots + (menu.folder?.content.children ?? [])) { slot in
                    let active = slot.id == menu.selected?.id
                    let available = menu.slots[slot.id] != nil
                    let center = menu.positions[slot.id, default: .zero]
                    let title = menu.session?.title(for: slot.content) ?? slot.content.title
                    Image(systemName: slot.content.symbol).accessibilityLabel(title).font(.title3).frame(width: RingSession.radius * 2, height: RingSession.radius * 2).background(
                        .regularMaterial, in: Circle()
                    ).overlay { Circle().strokeBorder(.primary.opacity(active ? 0.8 : 0.12), lineWidth: active ? 2 : 1) }.overlay(alignment: .topTrailing) {
                        if let children = slot.content.children { Text(children.count, format: .number).font(.caption2).monospacedDigit().padding(4).background(.regularMaterial, in: Circle()) }
                    }.overlay(alignment: .bottom) {
                        if let value = slot.content[case: \.value], let reading = levels.values[value.target] {
                            ProgressView(value: value.scale.fraction(of: reading)).controlSize(.mini).tint(.primary).frame(width: RingSession.radius).padding(.bottom, 6)
                        }
                    }.opacity(available ? 1 : 0.4).offset(x: center.x, y: center.y).accessibilityElement(children: .combine).accessibilityAddTraits(active ? .isSelected : []).accessibilityValue(
                        "Unavailable", isEnabled: !available)
                }
                if let slot = menu.selected {
                    let center = menu.positions[slot.id, default: .zero]
                    VStack {
                        Text(menu.session?.title(for: slot.content) ?? slot.content.title)
                        if let value = slot.content[case: \.value], let reading = levels.values[value.target] {
                            ProgressView(value: value.scale.fraction(of: reading)).tint(.primary)
                            Text(ActionValue.Level.scale.fraction(of: reading), format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        }
                    }.frame(maxWidth: RingSession.step * 2).padding(.horizontal).padding(.vertical, 4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).offset(
                        x: center.x * 0.65, y: center.y + (center.y > 0 ? -RingSession.step : RingSession.step))
                }
            }.frame(width: menu.size.width, height: menu.size.height).transaction { $0.animation = nil }
        }
    }
}
