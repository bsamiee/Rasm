private import Algorithms
internal import Concurrency
internal import CoreGraphics
private import Desktop
private import Dispatch
internal import Foundation
internal import InputMapping
private import Pointer
private import Synchronization
private import Tagged
internal import WindowControl
private import simd

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated final class InputRouter: Sendable {
    enum Delivery: Sendable {
        case recorded(UUID, NormalizedInput, InputContext, winner: UUID?, settlement: InputDecision<ActionValue>?)
        case context(InputContext, CGEventFlags)
        case progress(Duration)
        case service(InputDecision<ActionValue>, delivered: [InputEmission<ActionValue>], sent: Duration)
        case input(InputDecision<ActionValue>, prior: [InputDecision<ActionValue>], context: InputContext?, stroke: [InputDecision<ActionValue>])
        case due([InputDecision<ActionValue>])
        case interrupted(UUID?, InputContext, recording: UUID?, decisions: [InputDecision<ActionValue>], dropped: Int)

        fileprivate static func consecutive(_ earlier: Self, _ later: Self) -> Bool {
            switch (earlier, later) {
            case (.progress(let start), .progress(let end)): end >= start
            case (.input(let first, let before, nil, let path), .input(let last, let prior, nil, let stroke)):
                first.event.trigger == .movement && first.row == nil && last.row == nil && first.route == .pass && last.route == .pass && before.isEmpty && prior.isEmpty && path.isEmpty
                    && stroke.isEmpty && first.emissions.isEmpty && last.emissions.isEmpty && InputSource(first.event) == InputSource(last.event)
            default: false
            }
        }
    }

    private struct Drawing: Sendable {
        let opening: NormalizedInput
        let context: InputContext
        var points: [SIMD2<Double>]

        init(_ event: NormalizedInput, at point: CGPoint, in context: InputContext) {
            opening = event
            self.context = context
            points = [SIMD2(Double(point.x), Double(point.y))]
        }

        mutating func append(_ location: CGPoint?) {
            let point: CGPoint
            switch location {
            case let value?: point = value
            case nil: return
            }
            let next = SIMD2(Double(point.x), Double(point.y))
            switch points.last {
            case next: break
            case let last? where points.count > 1:
                let incoming = last - points[points.endIndex - 2]
                let outgoing = next - last
                switch simd_cross(incoming, outgoing).z {
                case 0 where simd_dot(incoming, outgoing) > 0: points[points.endIndex - 1] = next
                default: points.append(next)
                }
            default: points.append(next)
            }
        }

        func stroke(at time: Duration, distance: Double) -> NormalizedInput? {
            let moved = points.first.map { start in points.dropFirst().contains { simd_length_squared($0 - start) >= distance * distance } }
            return moved == true
                ? NormalizedInput(trigger: .stroke(points), edge: .pulse, timestamp: time, device: opening.device, modifiers: opening.modifiers, location: opening.location, instance: opening.instance)
                : nil
        }
    }

    private struct Recording: Sendable {
        let id: UUID
        let start = Duration.inputTime
        var stop = CGRect.null

        func passes(_ event: NormalizedInput) -> Bool {
            switch (event.trigger, event.edge) {
            case _ where event.timestamp < start: true
            case (.button(.left), .down), (.gesture(.click, _), .down), (.gesture(.tap, 1), .pulse): event.location.map(stop.contains) == true
            case (.button(.left), .up), (.gesture(.click, _), .up): true
            default: false
            }
        }
    }

    private struct State {
        var matcher = Matcher<ActionValue>(snapshot: RuleSnapshot(rules: [], timing: InputSettings.defaults), substitution: \.emittedTrigger)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
        var scheduled: Duration?
        var context = InputContext()
        var profiles = Profiles()
        var displays: [Desktop.Display] = []
        var surfaces: [(frame: CGRect, titleEnd: CGFloat)] = []
        var pointer: CGPoint?
        var recording: Recording?
        var suppressed: Set<InputSource> = []
        var buttons: [InputSource: MouseButton] = [:]
        var contacts: [InputSource: Int] = [:]
        var drawings: [InputSource: Drawing] = [:]
        var overflow: [Delivery] = []

        mutating func due(at time: Duration) -> Delivery? {
            let decisions = matcher.advance(to: time)
            return decisions.isEmpty ? nil : .due(decisions)
        }

        mutating func schedule() {
            let next = matcher.nextDeadline
            switch next {
            case scheduled: break
            default:
                scheduled = next
                let deadline = next.map { DispatchTime(uptimeNanoseconds: UInt64(clamping: $0.attoseconds / Duration.nanoseconds(1).attoseconds)) }
                timer.schedule(deadline: deadline ?? .distantFuture)
            }
        }

        func effective(_ event: NormalizedInput, application: String? = nil) -> InputContext {
            var captured = context
            captured.application = application ?? context.application
            captured.device = event.device
            captured.profile = event.device.flatMap { profiles.profile(for: Device.ID(rawValue: $0))?.rawValue }
            switch event.location ?? pointer {
            case let point?:
                let screen = displays.display(at: point)
                captured.display = screen?.id.rawValue
                captured.region =
                    switch screen {
                    case let display? where display.notch?.contains(point) == true: .notch
                    case let display? where point.y < display.usableBounds.minY: .menuBar
                    case let display? where !display.usableBounds.contains(point): .dock
                    case .some: surfaces.first { $0.frame.contains(point) }.map { point.y < $0.titleEnd ? .titleBar : .content }
                    case nil: nil
                    }
            case nil: break
            }
            return captured
        }

        mutating func observe(_ event: NormalizedInput, from source: InputSource) {
            switch (event.trigger, event.edge) {
            case (.button(let button), .down): buttons[source] = button
            case (.button, .up), (.button, .cancel): buttons[source] = nil
            case (.gesture(.rest, let count), .down), (.gesture(.rest, let count), .change): contacts[source] = count
            case (.gesture(.rest, _), .up), (.gesture(.rest, _), .cancel): contacts[source] = nil
            default: return
            }
            context.buttons = Set(buttons.values)
            context.fingers = contacts.values.max() ?? 0
        }

        mutating func capture(_ id: UUID, _ event: NormalizedInput, in current: InputContext, settlement: InputDecision<ActionValue>? = nil) -> Delivery {
            recording = nil
            drawings.removeAll(keepingCapacity: true)
            var latest = current
            (latest.buttons, latest.fingers) = (context.buttons, context.fingers)
            return .recorded(id, event, latest, winner: matcher.binding(for: event, in: current)?.id, settlement: settlement)
        }

        func drawing(for event: NormalizedInput) -> InputSource? { drawings.keys.first { $0.device == event.device && $0.instance == event.instance } }

        mutating func endDrawing(_ event: NormalizedInput, from source: InputSource) -> Drawing? {
            var path = drawings.removeValue(forKey: source)
            path?.append(event.location)
            return event.edge == .up ? path : nil
        }

        mutating func route(_ event: NormalizedInput, application: String?, viewing: Bool) -> (InputRouteDecision, Delivery?) {
            pointer = event.location ?? pointer
            switch event.trigger {
            case .movement:
                let drawing = self.drawing(for: event)
                switch drawing {
                case let source?: drawings[source]?.append(event.location)
                case nil: break
                }
                switch recording {
                case .some: return (drawing == nil ? .pass : .consume, nil)
                case nil where !matcher.tracksMovement:
                    let motion = viewing ? InputDecision<ActionValue>(event: event, target: .focused, route: .pass, emissions: []) : nil
                    return (.pass, motion.map { .input($0, prior: [], context: nil, stroke: []) })
                case nil: break
                }
            default: break
            }
            let source = InputSource(event)
            observe(event, from: source)
            let current = effective(event, application: application)
            switch suppressed.firstIndex(of: source) {
            case let index?:
                switch event.edge {
                case .up, .cancel:
                    suppressed.remove(at: index)
                    let path = endDrawing(event, from: source)
                    switch (recording?.id, path) {
                    case (let id?, let path?):
                        let sample = path.stroke(at: event.timestamp, distance: matcher.snapshot.timing.dragDistance) ?? path.opening
                        return (.consume, capture(id, sample, in: path.context))
                    default: break
                    }
                default: break
                }
                switch event.trigger {
                case .key:
                    let decision = InputDecision<ActionValue>(event: event, target: .focused, route: .consume, emissions: [])
                    return (.consume, .input(decision, prior: [], context: current, stroke: []))
                default: return (.consume, .context(current, event.modifiers))
                }
            case nil: break
            }
            switch (recording, event.trigger, event.edge) {
            case (.some, .application, _), (.some, .device, _): return (.pass, nil)
            case (.some, .gesture(.rest, _), _): return (.pass, .context(current, event.modifiers))
            case (.some, .wheel, .change) where !event.interruptsPress: return (.pass, nil)
            case (let active?, _, _) where !drawings.isEmpty || active.passes(event):
                switch event.trigger {
                case .key:
                    let key = InputDecision<ActionValue>(event: event, target: .focused, route: .pass, emissions: [], interruptsPress: false)
                    return (.pass, .input(key, prior: [], context: current, stroke: []))
                default: return (.pass, .context(current, event.modifiers))
                }
            case (let active?, _, .down), (let active?, _, .pulse), (let active?, .wheel, .change), (let active?, .axis, .change):
                switch (event.edge, event.trigger, event.location) {
                case (.down, .button, let point?):
                    suppressed.insert(source)
                    drawings[source] = Drawing(event, at: point, in: current)
                    return (.consume, .context(current, event.modifiers))
                case (.down, _, _): suppressed.insert(source)
                default: break
                }
                let settlement: InputDecision<ActionValue>? =
                    switch event.trigger {
                    case .key: InputDecision(event: event, target: .focused, route: .consume, emissions: [])
                    default: nil
                    }
                return (.consume, capture(active.id, event, in: current, settlement: settlement))
            default: break
            }
            let (prior, decision) = matcher.process(event, in: current)
            let passing = decision.route == .pass
            let stroke: [InputDecision<ActionValue>]
            switch (event.trigger, event.edge, event.location) {
            case (.button, .down, let point?) where passing && matcher.index.tracksStrokes && drawing(for: event) == nil:
                drawings[source] = Drawing(event, at: point, in: current)
                stroke = []
            case (.button, .up, _), (.button, .cancel, _):
                switch endDrawing(event, from: source) {
                case let path? where passing:
                    let sample = path.stroke(at: event.timestamp, distance: matcher.snapshot.timing.dragDistance)
                    stroke =
                        sample.map { input in
                            let result = matcher.process(input, in: path.context)
                            return result.prior + [result.decision]
                        } ?? []
                default: stroke = []
                }
            default: stroke = []
            }
            let projected: InputContext? =
                switch event.trigger {
                case .movement, .application, .device: nil
                default: current
                }
            let skip = projected == nil && !viewing && prior.isEmpty && decision.row == nil && passing
            return (decision.route, skip ? nil : .input(decision, prior: prior, context: projected, stroke: stroke))
        }

        mutating func cancel(device: UUID?, dropped: Int = 0) -> Delivery {
            let id = device == nil ? recording.take()?.id : nil
            suppressed = suppressed.filter { device != nil && $0.device != device }
            buttons = buttons.filter { device != nil && $0.key.device != device }
            contacts = contacts.filter { device != nil && $0.key.device != device }
            drawings = drawings.filter { device != nil && $0.key.device != device }
            context.fingers = contacts.values.max() ?? 0
            context.buttons = Set(buttons.values)
            return .interrupted(device, context, recording: id, decisions: matcher.cancel(device: device), dropped: dropped)
        }
    }

    private let state = Mutex(State())
    private let deliveries = RingBuffer<Delivery>(capacity: Devices.Timing().capacity)
    private let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let waiting = Atomic(false)
    private let overflow = Atomic(false)
    private let lost = Atomic(0)
    private let viewing = Atomic(false)
    let viewer = Broadcast<InputDecision<ActionValue>>()

    init() {
        state.withLock { current in
            current.timer.setEventHandler { [weak self] in self?.advance() }
            current.timer.activate()
        }
    }

    deinit { state.withLock { $0.timer.cancel() } }

    var changes: AsyncStream<Void> { signals.stream }

    func events(capacity: Int) -> AsyncStream<InputDecision<ActionValue>> {
        viewer.stream(bufferingPolicy: .bufferingNewest(capacity)) { [weak self] in
            self?.viewing.store(true, ordering: .releasing)
            return { [weak self] in self?.viewing.store(false, ordering: .releasing) }
        }
    }

    func isRecording(_ event: NormalizedInput) -> Bool { state.withLockIfAvailable { $0.recording != nil || $0.suppressed.contains(InputSource(event)) } ?? false }

    // --- [CONFIGURATION]

    func configure(_ snapshot: RuleSnapshot<ActionValue>) {
        let index = RuleSnapshot<ActionValue>.Index(snapshot)
        deliver { current in
            current.matcher.index = index
            let captured = current.suppressed
            current.drawings = current.drawings.filter { captured.contains($0.key) }
            return current.due(at: .inputTime)
        }
    }

    func desktop(_ snapshot: DesktopSnapshot, titleHeight: CGFloat) {
        let windows = snapshot.windows.lazy.filter { !$0.isHidden && !$0.isMinimized && $0.opacity > 0 }.sorted(using: KeyPathComparator(\.stackingOrder))
        let surfaces = windows.map { (frame: $0.frame, titleEnd: $0.frame.minY + ($0.isFullscreen ? 0 : titleHeight)) }
        let pointer = CGEvent(source: nil)?.location
        state.withLock { ($0.displays, $0.surfaces, $0.pointer) = (snapshot.displays, surfaces, pointer ?? $0.pointer) }
    }

    func update(_ context: InputContext, profiles: Profiles) {
        state.withLock { current in
            let transient = (current.context.buttons, current.context.fingers)
            (current.context, current.profiles) = (context, profiles)
            (current.context.buttons, current.context.fingers) = transient
        }
    }

    func placeStop(_ frame: CGRect?, for id: UUID) {
        state.withLock { current in
            switch current.recording?.id {
            case id?: current.recording?.stop = frame ?? .null
            default: break
            }
        }
    }

    func record(_ capture: UUID?) {
        deliver { current in
            let paired = current.suppressed
            let interruption = capture == nil ? nil : current.cancel(device: nil)
            current.recording = capture.map { Recording(id: $0) }
            current.suppressed = paired
            current.drawings.removeAll(keepingCapacity: true)
            return interruption
        }
    }

    func receive(_ event: NormalizedInput) {
        deliver { current in
            switch current.recording?.id {
            case let capture? where current.drawings.isEmpty:
                let context = current.effective(event)
                return current.capture(capture, event, in: context)
            default: return nil
            }
        }
    }

    func binding(for event: NormalizedInput) -> InputBinding<ActionValue>? { state.withLock { $0.matcher.binding(for: event, in: $0.effective(event)) } }

    // --- [DELIVERY]

    private var signal: AsyncStream<Void>.Continuation? { waiting.exchange(true, ordering: .acquiringAndReleasing) ? nil : signals.continuation }

    private func deliver(_ operation: (inout State) -> Delivery?) {
        let wake = state.withLock { current -> AsyncStream<Void>.Continuation? in
            defer { current.schedule() }
            switch operation(&current) {
            case let item?:
                let written: Void? = current.overflow.isEmpty ? deliveries.write { $0 = item } : nil
                switch written {
                case nil:
                    current.overflow.append(item)
                    overflow.store(true, ordering: .releasing)
                case .some: break
                }
                return signal
            case nil: return nil
            }
        }
        wake?.yield(())
    }

    func send(_ event: NormalizedInput, application: String? = nil) { deliver { $0.route(event, application: application, viewing: viewing.load(ordering: .acquiring)).1 } }

    func route(_ event: NormalizedInput, intercept: ((NormalizedInput) -> Bool)? = nil) -> InputRouteDecision {
        switch intercept {
        case let accept? where accept(event): return .consume
        default: break
        }
        let result: (InputRouteDecision, AsyncStream<Void>.Continuation?)? =
            state.withLockIfAvailable { current in
                switch current.overflow.first {
                case .some: return nil
                case nil:
                    return deliveries.write { slot in
                        let (route, output) = current.route(event, application: nil, viewing: viewing.load(ordering: .acquiring))
                        slot = output
                        current.schedule()
                        return (route, output == nil ? nil : signal)
                    }
                }
            } ?? nil
        switch (result, event.edge) {
        case (let (route, wake)?, _):
            wake?.yield(())
            return route
        case (nil, .up), (nil, .cancel), (nil, .down):
            lost.wrappingAdd(1, ordering: .releasing)
            signal?.yield(())
        case (nil, .pulse), (nil, .change): break
        }
        return .pass
    }

    func watermark(through time: Duration) { deliver { _ in .progress(time) } }

    func interrupt(at time: Duration) {
        deliver { current in
            current.matcher.interrupt(at: time)
            return current.due(at: time)
        }
    }

    func perform(_ decision: InputDecision<ActionValue>, delivered: [InputEmission<ActionValue>], sent: Duration) { deliver { _ in .service(decision, delivered: delivered, sent: sent) } }

    private func advance() {
        deliver { current in
            current.scheduled = nil
            return current.due(at: .inputTime)
        }
    }

    func drain(into batch: inout [Delivery], _ dispatch: (Delivery) -> Void) {
        waiting.store(false, ordering: .releasing)
        let ready = sequence(state: deliveries) { $0.popFirst() }
        batch.append(contentsOf: ready)
        switch lost.load(ordering: .acquiring) {
        case 0 where !overflow.load(ordering: .acquiring): break
        default:
            state.withLock { current in
                batch.append(contentsOf: ready)
                batch.append(contentsOf: current.overflow)
                current.overflow.removeAll(keepingCapacity: true)
                overflow.store(false, ordering: .releasing)
                switch lost.exchange(0, ordering: .acquiringAndReleasing) {
                case 0: break
                case let count:
                    batch.append(current.cancel(device: nil, dropped: count))
                    current.schedule()
                }
            }
        }
        batch.lazy.chunked(by: Delivery.consecutive).compactMap(\.last).forEach(dispatch)
        batch.removeAll(keepingCapacity: true)
    }

    func cancel(device: UUID? = nil) { deliver { $0.cancel(device: device) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration { nonisolated static var inputTime: Self { SuspendingClock().systemEpoch.duration(to: .now) } }
