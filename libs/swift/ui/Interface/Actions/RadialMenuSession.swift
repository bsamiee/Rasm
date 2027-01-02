internal import AppKit
internal import Concurrency
public import CoreGraphics
private import Darwin
internal import Desktop
internal import Encoding
public import Observation
internal import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class RadialMenuSession<ID: Hashable & Sendable> {
    public enum Ending: Hashable, Sendable {
        case chosen(ID)
        case adjusted(ID)
        case cancelled
    }

    public enum Anchor: Hashable, Sendable {
        case pointer
        case point(CGPoint)
        case display(CGRect)

        @MainActor var point: CGPoint {
            switch self {
            case .pointer: NSEvent.mouseLocation
            case .point(let point): point
            case .display(let frame): CGPoint(x: frame.midX, y: frame.midY)
            }
        }
    }

    public enum Input: Hashable, Sendable {
        case point(CGPoint)
        case stick(CGVector)
        case move(by: CGVector? = nil)
        case click
        case button(isPressed: Bool)
        case scroll(by: Double, isContinuing: Bool = false)
        case step(Int)
        case activate(ID)
        case confirm
        case release
        case cancel
    }

    @MainActor @Observable final class Opening {
        let inputs: AsyncStream<Input>.Continuation
        let invocation: RadialMenu<ID>.Invocation?
        let center: RadialItem<ID>?
        let threshold: CGFloat
        let span: CGFloat
        var tracking: Tracking
        @ObservationIgnored var close: (@MainActor () -> Void)?
        @ObservationIgnored var drag: (id: ID, start: Double, travel: CGFloat)?
        @ObservationIgnored var scroll: Double?

        init(_ inputs: AsyncStream<Input>.Continuation, tracking: Tracking, style: RadialMenuStyle, center: RadialItem<ID>?, invocation: RadialMenu<ID>.Invocation?) {
            (self.inputs, self.tracking, self.center, self.invocation) = (inputs, tracking, center, invocation)
            threshold = style.dragThreshold.nonnegativeFinite ?? 0
            span = style.dragDistance?.positiveFinite ?? 2 * style.metrics.radius
        }

        func receive(_ input: Input, mirrored: Bool) -> Ending? {
            let id = tracking.selected?.id
            let result: Tracking.Disposition
            switch input {
            case .cancel: return .cancelled
            case .move(let movement?):
                let delta = mirrored ? CGVector(dx: -movement.dx, dy: movement.dy) : movement
                switch drag {
                case let drag?:
                    let travel = drag.travel + delta.dx
                    let distance = max(0, abs(travel) - threshold) / span
                    self.drag?.travel = travel
                    adjust(drag.id) { _, scale in distance == 0 ? drag.start : scale.snap(scale.value(at: scale.fraction(of: drag.start) + Double(travel < 0 ? -distance : distance))) }
                case nil: tracking = scroll == nil ? tracking.moving(by: delta) : tracking
                }
                return nil
            case .stick(let vector):
                _ = tracking.receive(.stick(mirrored ? CGVector(dx: -vector.dx, dy: vector.dy) : vector))
                return nil
            case .point(let point):
                let x = mirrored ? 2 * tracking.origin.x - point.x : point.x
                _ = tracking.receive(.point(CGPoint(x: x, y: point.y)))
                return nil
            case .release: result = tracking.isLatched ? .pending : tracking.receive(input)
            case .button(false):
                let held = drag.take()
                result = held != nil && (tracking.isLatched || tracking.selected?.acceptsOnClick == true) ? tracking.accept() : .pending
            case _ where drag != nil: return nil
            case .button(true):
                drag = id.flatMap { id in invocation?.placement(of: id).map { (id, $0.value.value, 0) } }
                result = drag == nil ? tracking.receive(input) : .pending
            case .scroll(let steps, let continuing):
                let placed = id.flatMap { invocation?.placement(of: $0) }
                let total = (scroll ?? 0) + steps
                let whole = total.rounded(.towardZero)
                scroll = continuing && placed != nil ? total - whole : nil
                switch id {
                case let id? where whole.isFinite && whole != 0:
                    adjust(id) { value, scale in scale.neighbor(of: value, by: whole) }
                    return invocation?.hasEnded == true ? .cancelled : nil
                case .some, nil: return nil
                }
            case .activate(let id) where center?.isEnabled == true && center?.id == id: result = .selected(id)
            case .activate, .confirm, .step, .click, .move(nil): result = tracking.receive(input)
            }
            switch result {
            case .pending: return nil
            case .cancelled: return .cancelled
            case .selected(let choice): return (choice ?? (center?.isEnabled == true ? center?.id : nil)).map { id in invocation?.placement(of: id) == nil ? .chosen(id) : .adjusted(id) } ?? .cancelled
            }
        }

        private func adjust(_ id: ID, to next: (Double, NumericScale) -> Double?) { invocation?.adjust(id, onCancel: { inputs.yield(.cancel) }, to: next) }
    }

    private let isMirrored: Bool
    private let style: RadialMenuStyle
    private let panel: SurfacePanel<RadialMenu<ID>>
    private let pointer: PointerLock
    private nonisolated let inputs = Mutex<AsyncStream<Input>.Continuation?>(nil)
    private var opening: Opening?

    public convenience init(
        profile: PanelProfile = .hudOverlay(), theme: Theme = .system, transition: SurfaceTransitionConfiguration? = nil, events: PointerEventSource = .appKit, host: PanelHost = .live
    ) { self.init(profile: profile, theme: theme, transition: transition, pointer: PointerLock(events: events), host: host) }

    init(profile: PanelProfile = .hudOverlay(), theme: Theme = .system, transition: SurfaceTransitionConfiguration? = nil, pointer: PointerLock, host: PanelHost) {
        self.pointer = pointer
        style = theme.radialMenu
        isMirrored = theme.radialMenu.layoutDirection.map { $0 == .rightToLeft } ?? (host.offscreen == nil && NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft)
        panel = SurfacePanel(profile: profile, theme: theme, transitionConfiguration: transition ?? theme.radialMenu.transition, host: host)
    }

    public var isPresented: Bool { opening != nil && panel.isPresented }
    public var tracking: Tracking? { opening?.tracking }
    public nonisolated func send(_ input: Input) { inputs.withLock { $0 }?.yield(input) }

    public func present(
        _ items: [RadialItem<ID>?], at anchor: Anchor = .pointer, within bounds: CGRect? = nil, fitsDisplay: Bool = true, center: RadialItem<ID>? = nil, centerRadius: Double? = nil,
        isLatched: Bool = false, dragThreshold: CGFloat? = nil, invocation: RadialMenu<ID>.Invocation? = nil, label: @escaping @MainActor (ID) -> RadialMenuLabel
    ) async throws(InterfaceError) -> Ending {
        opening?.close?()
        var style = self.style
        style.metrics = centerRadius.map(style.metrics.centered(within:)) ?? style.metrics
        style.dragThreshold = dragThreshold ?? style.dragThreshold
        var tracking = Tracking(items, style: style, isLatched: isLatched)
        let point = anchor.point
        let radius = tracking.extent + (style.margin.nonnegativeFinite ?? 0)
        let room: CGRect? =
            switch anchor {
            case .display(let display): bounds ?? display
            case .point, .pointer: bounds ?? NSScreen.screens.screen(at: point)?.visibleFrame
            }
        let size = CGSize(width: 2 * radius, height: 2 * radius)
        let origin = (fitsDisplay ? room : nil).map { style.metrics.origin(for: point, in: $0, fitting: size) } ?? point
        tracking.origin = origin
        tracking.pointer = point
        let frame = CGRect(origin: origin, size: .zero).insetBy(dx: -radius, dy: -radius)
        let (events, continuation) = AsyncStream<Input>.makeStream()
        let active = Opening(continuation, tracking: tracking, style: style, center: center, invocation: invocation)
        active.close = { [weak self] in self?.close() }
        opening = active
        inputs.withLock { $0 = continuation }
        defer { active.close?() }
        let shown = panel.show(at: .frame(frame)) { RadialMenu(active, label: label) }
        try InterfaceError.require(shown && panel.isPresented, .unavailablePanel)
        panel.onDismiss = { _ in continuation.yield(.cancel) }
        let locked = pointer.lock(window: panel.panelWindow, onDelta: { delta, _ in continuation.yield(.move(by: delta)) }, onRelease: { _ in continuation.yield(.cancel) })
        try InterfaceError.require(locked, .unavailablePointer(pointer.lastReleaseReason ?? .cursorInUse))
        var iterator = events.makeAsyncIterator()
        var ending: Ending?
        while ending == nil, let input = await iterator.next(isolation: #isolation), opening === active, !Task.isCancelled { ending = active.receive(input, mirrored: isMirrored) }
        let result: Ending = Task.isCancelled ? .cancelled : ending ?? .cancelled
        return switch invocation?.end(reverting: result == .cancelled) {
        case .accepted?, nil: result
        case .cancelled?, .alreadyEnded?: .cancelled
        }
    }

    private func close() {
        let active = opening.take()
        active?.close = nil
        inputs.withLock { $0 = nil }
        active?.inputs.finish()
        panel.onDismiss = nil
        pointer.unlock()
        panel.dismiss()
        active?.invocation?.end(reverting: true)
    }
}

// --- [ADJUSTMENTS] ---------------------------------------------------------------------

@MainActor @Observable private final class AdjustmentReading {
    var value: Double

    init(_ value: Double) { self.value = value }
}

extension RadialMenuSession {
    public func adjusting<Target: Hashable & Sendable, Source: Sendable, Edit: Sendable, DeviceFailure: Error, Failure: Error>(
        _ targets: Set<Target>, read: @escaping @Sendable (Target) async throws(Failure) -> (source: Source, value: Double)?, begin: @escaping @Sendable (Source) async throws(DeviceFailure) -> Edit,
        write: @escaping @Sendable (Edit, Double) async throws(DeviceFailure) -> Void, finish: @escaping @Sendable (Edit, Bool) async throws(DeviceFailure) -> Void,
        failure: (DeviceFailure) -> Failure, report: (Failure) -> Void, present: @MainActor ([Target: EditSession<Double>]) async throws(Failure) -> Ending
    ) async throws(Failure) -> Ending {
        let readings = await targets.concurrentMap { target in (target, await Result { () async throws(Failure) in try await read(target) }) }
        readings.compactMap { $0.1.failure }.forEach(report)
        let sources = Dictionary(uniqueKeysWithValues: readings.compactMap { target, result in (result.success ?? nil).map { (target, $0) } })
        let updates = Broadcast<(target: Target, value: Double, source: Source)>()
        let changes = updates.stream(bufferingNewest: max(1, sources.count), coalescingBy: { $0.target })
        let sessions = Dictionary(
            uniqueKeysWithValues: sources.map { target, source in
                let reading = AdjustmentReading(source.value)
                let value = Binding(get: { @MainActor in reading.value }) { @MainActor next in
                    reading.value = next
                    updates.yield((target, next, source.source))
                }
                return (target, EditSession(value))
            })
        @Sendable func apply() async -> (edits: [Target: Edit], error: DeviceFailure?) {
            var edits: [Target: Edit] = [:]
            do throws(DeviceFailure) {
                try await changes.forEach { change async throws(DeviceFailure) in
                    let (target, value, source) = change.element
                    let edit: Edit
                    switch edits[target] {
                    case let open?: edit = open
                    case nil:
                        edit = try await begin(source)
                        edits[target] = edit
                    }
                    try await write(edit, value)
                }
                return (edits, nil)
            } catch {
                self.send(.cancel)
                return (edits, error)
            }
        }
        async let applied = apply()
        let outcome = await Result { () async throws(Failure) in try await present(sessions) }
        updates.finish()
        let (edits, error) = await applied
        let commit = !Task.isCancelled && error == nil && outcome.failure == nil && outcome.success != .cancelled
        let failures = await edits.values.concurrentMap { edit in await DeviceFailure.failure { () async throws(DeviceFailure) in try await finish(edit, commit) } }
        let errors = failures.compactMap(\.self).map(failure)
        errors.forEach(report)
        try error.map(failure)?.raise()
        let result = try outcome.get()
        return commit && errors.isEmpty ? result : .cancelled
    }
}
