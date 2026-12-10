public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct HoverDwell: Equatable, Hashable, Sendable {
    public static let immediate = Self(enterDelay: .zero, exitDelay: .zero)
    public static let asymmetric = Self(enterDelay: .milliseconds(90), exitDelay: .milliseconds(220))

    public let enterDelay: Duration
    public let exitDelay: Duration

    public init(enterDelay: Duration = .zero, exitDelay: Duration = .zero) {
        self.enterDelay = max(.zero, enterDelay)
        self.exitDelay = max(.zero, exitDelay)
    }
}

public struct HoverIntentState: Equatable, Sendable {
    // --- [TYPES]

    public enum Event: Equatable, Sendable {
        case pointerChanged(inside: Bool)
        case eligibilityChanged(allowed: Bool)
        case dwellCompleted(target: Bool)
        case disappeared
    }

    public struct Step: Equatable, Sendable {
        public let admittedChanged: Bool?
        public let scheduleDelay: Duration?
        public let state: HoverIntentState
    }

    // --- [STATE]

    public private(set) var isInside: Bool
    public private(set) var isAllowed: Bool
    public private(set) var isAdmitted: Bool
    public private(set) var pendingTarget: Bool?

    public init(
        isInside: Bool = false,
        isAllowed: Bool = true,
        isAdmitted: Bool = false,
        pendingTarget: Bool? = nil,
    ) {
        self.isInside = isInside
        self.isAllowed = isAllowed
        self.isAdmitted = isAdmitted
        self.pendingTarget = pendingTarget
    }

    // --- [TRANSITIONS]

    public func next(on event: Event, dwell: HoverDwell) -> Step {
        var next = self
        switch event {
            case .pointerChanged(let inside):
                next.isInside = inside
            case .eligibilityChanged(let allowed):
                next.isAllowed = allowed
            case .dwellCompleted(let target):
                guard next.pendingTarget == target else {
                    return Step(admittedChanged: nil, scheduleDelay: nil, state: self)
                }
                next.pendingTarget = nil
                let desired = next.isAllowed && next.isInside
                guard desired == target, next.isAdmitted != target else {
                    return Step(admittedChanged: nil, scheduleDelay: nil, state: next)
                }
                next.isAdmitted = target
                return Step(admittedChanged: target, scheduleDelay: nil, state: next)
            case .disappeared:
                next.isInside = false
                return next.revokingAdmitted()
        }

        guard next.isAllowed else { return next.revokingAdmitted() }

        let desired = next.isInside
        guard desired != next.isAdmitted else {
            next.pendingTarget = nil
            return Step(admittedChanged: nil, scheduleDelay: nil, state: next)
        }

        let delay = desired ? dwell.enterDelay : dwell.exitDelay
        if delay <= .zero {
            next.pendingTarget = nil
            next.isAdmitted = desired
            return Step(admittedChanged: desired, scheduleDelay: nil, state: next)
        }

        next.pendingTarget = desired
        return Step(admittedChanged: nil, scheduleDelay: delay, state: next)
    }

    private func revokingAdmitted() -> Step {
        var next = self
        next.pendingTarget = nil
        let changed: Bool? = next.isAdmitted ? false : nil
        next.isAdmitted = false
        return Step(admittedChanged: changed, scheduleDelay: nil, state: next)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var suppressesPointerHover = false
}

extension View {
    public func onAdmittedHover(
        dwell: HoverDwell = .immediate,
        _ action: @escaping @MainActor (Bool) -> Void,
    ) -> some View {
        modifier(AdmittedHoverModifier(dwell: dwell, action: action))
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View {
        environment(\.suppressesPointerHover, suppressed)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AdmittedHoverModifier: ViewModifier {
    private struct PendingSchedule: Equatable {
        let generation: UInt64
        let target: Bool
        let delay: Duration
    }

    @MainActor
    private final class Tracker {
        var machine = HoverIntentState()
        var scheduleGeneration: UInt64 = 0

        func apply(
            _ event: HoverIntentState.Event,
            dwell: HoverDwell,
            pending: Binding<PendingSchedule?>,
            action: @MainActor (Bool) -> Void,
        ) {
            let step = machine.next(on: event, dwell: dwell)
            machine = step.state
            if let delay = step.scheduleDelay, let target = step.state.pendingTarget {
                scheduleGeneration &+= 1
                pending.wrappedValue = PendingSchedule(generation: scheduleGeneration, target: target, delay: delay)
            } else {
                pending.wrappedValue = nil
            }
            if let admitted = step.admittedChanged { action(admitted) }
        }
    }

    let dwell: HoverDwell
    let action: @MainActor (Bool) -> Void

    @Environment(\.suppressesPointerHover) private var suppressed
    @Environment(\.isEnabled) private var enabled
    @State private var tracker = Tracker()
    @State private var pending: PendingSchedule?

    func body(content: Content) -> some View {
        let allowed = enabled && !suppressed
        content
            .onHover { inside in
                tracker.apply(.pointerChanged(inside: inside), dwell: dwell, pending: $pending, action: action)
            }
            .onChange(of: allowed, initial: true) { _, isAllowed in
                tracker.apply(.eligibilityChanged(allowed: isAllowed), dwell: dwell, pending: $pending, action: action)
            }
            .onChange(of: dwell) { _, updated in
                tracker.apply(.eligibilityChanged(allowed: allowed), dwell: updated, pending: $pending, action: action)
            }
            .task(id: pending) {
                guard let current = pending else { return }
                do {
                    try await ContinuousClock.continuous.sleep(for: current.delay)
                } catch {
                    return
                }
                guard pending == current else { return }
                tracker.apply(.dwellCompleted(target: current.target), dwell: dwell, pending: $pending, action: action)
            }
            .onDisappear {
                tracker.apply(.disappeared, dwell: dwell, pending: $pending, action: action)
            }
    }
}
