public import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum InterfaceCondition: Sendable {
    case focused
    case selected(Bool)
    case value(AttributeScalar)

    fileprivate var notifications: [NSAccessibility.Notification] {
        switch self {
        case .focused: [.focusedUIElementChanged]
        case .selected: [.selectedChildrenChanged, .selectedRowsChanged, .selectedCellsChanged, .selectedColumnsChanged]
        case .value: [.valueChanged]
        }
    }

    fileprivate var isFocus: Bool {
        switch self {
        case .focused: true
        case .selected, .value: false
        }
    }

    fileprivate var isElementScoped: Bool {
        switch self {
        case .value: true
        case .focused, .selected: false
        }
    }

    fileprivate func matches(_ element: AXUIElement) throws(AccessibilityError) -> Bool? {
        switch self {
        case .focused: try element.requiredFlag(.focused)
        case .selected(let selected): try element.requiredFlag(.selected) == selected
        case .value(let expected): try element.unprotected { () throws(AccessibilityError) in try element.value(.value)?.scalar == expected }
        }
    }
}

extension InterfaceCondition {
    static func wait<Owner: Actor, C: Clock<Duration>>(
        on owner: isolated Owner, until expires: C.Instant, clock: C, timeout: Duration, stopped: AsyncStream<Void>, requiring current: @escaping @Sendable (isolated Owner) throws(AutomationError) -> Void,
        reading read: @escaping @Sendable (Duration) async throws(AutomationError) -> Bool?,
        observing observe: @escaping @Sendable (Duration, @Sendable () async throws(AutomationError) -> Bool) async throws(AutomationError) -> Bool
    ) async throws(AutomationError) {
        let allowance = { @Sendable () throws(AutomationError) -> Duration in
            let remaining = clock.now.duration(to: expires)
            try AutomationError.require(remaining > .zero, .unanswered)
            return timeout > .zero ? min(timeout, remaining) : remaining
        }
        let check = { @Sendable () async throws(AutomationError) -> Bool in
            try await current(owner)
            let matched = try await AutomationError.require(read(allowance()), or: .secureField)
            try await current(owner)
            return matched
        }
        let reached = try await Task.withDeadline(at: expires, clock: clock) { () async throws(AutomationError) -> Bool in
            try await Task.race(
                { () async throws(AutomationError) -> Bool in try await observe(allowance(), check) },
                against: { () async -> Result<Bool, AutomationError>? in
                    _ = await stopped.first { _ in true }
                    return .failure(Task.isCancelled ? .cancelled : .system(.noSuchProcess))
                })
        }
        try AutomationError.checkCancellation()
        try current(owner)
        try AutomationError.require(reached == true && clock.now < expires, .unanswered)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func wait(
        for condition: InterfaceCondition, on reference: ElementReference, within deadline: Duration, pollingEvery interval: Duration? = nil, clock: some Clock<Duration> = SuspendingClock()
    ) async throws(AutomationError) {
        let expires = clock.now.advanced(by: deadline)
        try requireOpen()
        let target = try scopedElement(reference)
        let (client, process, timeout) = (accessibility, instance.process, policy.timing.messaging)
        let element = target.bound(to: client)
        let id = try AutomationError.require(elementReferences.identities[target.element], or: .notOpen(nearest: nil))
        let cadence = interval ?? max(.milliseconds(10), min(timeout, deadline / 4))
        let isRemoteFocus = condition.isFocus && target.receiver != process
        let host = isRemoteFocus ? channels.notices(of: .focusedUIElementChanged) : AsyncStream<Void> { $0.finish() }
        let stopped = channels.stopping.stream()
        try await InterfaceCondition.wait(
            on: self, until: expires, clock: clock, timeout: timeout, stopped: stopped,
            requiring: { session throws(AutomationError) in
                try session.requireOpen()
                _ = try session.scopedElement(reference, matching: (id, element))
            },
            reading: { limit async throws(AutomationError) in try await AutomationError.catching { try await target.read(in: process, via: client, timeout: limit, condition.matches) } },
            observing: { limit, check async throws(AutomationError) in
                let subject = try condition.isElementScoped ? element : AutomationError.catching { try client.application(target.receiver) }
                return try await subject.withMessagingTimeout(limit).withNotifications(condition.notifications, bufferingPolicy: .bufferingNewest(1), mapping: AutomationError.init) {
                    updates async throws(AutomationError) in
                    let polling = AsyncTimerSequence(interval: max(clock.minimumResolution, cadence), clock: clock).map { _ in () }
                    let initial = try await check()
                    return try await AutomationError.catching { try await initial ? true : merge(updates.map { _ in () }, host, polling).contains { _ in try await check() } }
                }
            })
    }
}
