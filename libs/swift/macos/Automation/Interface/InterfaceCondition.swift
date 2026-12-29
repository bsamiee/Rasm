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

    fileprivate func matches(_ element: AXUIElement) throws(AccessibilityError) -> Bool? {
        switch self {
        case .focused: try element.requiredFlag(.focused)
        case .selected(let selected): try element.requiredFlag(.selected) == selected
        case .value(let expected): try element.unprotected { () throws(AccessibilityError) in try element.value(.value)?.scalar == expected }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func wait(
        for condition: InterfaceCondition, on reference: ElementReference, within deadline: Duration, pollingEvery interval: Duration? = nil, clock: some Clock<Duration> = SuspendingClock()
    ) async throws(AutomationError) {
        try requireOpen()
        let target = try scopedElement(reference)
        let client = accessibility
        let subject: Element =
            switch condition {
            case .focused, .selected: try AutomationError.catching { try client.application(target.receiver) }
            case .value: target.bound(to: client)
            }
        let timeout = policy.messagingTimeout
        let source = subject.withMessagingTimeout(min(deadline, timeout))
        let stopped = stopping.stream()
        let process = instance.process
        let notifications = condition.notifications
        let expires = clock.now.advanced(by: deadline)
        let cadence = interval ?? max(.milliseconds(10), min(timeout, deadline / 4))
        let polling = AsyncTimerSequence(interval: max(clock.minimumResolution, cadence), clock: clock).map { _ in () }
        let host =
            switch condition {
            case .focused where target.receiver != process: notices(of: .focusedUIElementChanged)
            default: AsyncStream<Void> { $0.finish() }
            }
        let read = { @Sendable () async throws(AutomationError) -> Bool in
            let remaining = clock.now.duration(to: expires)
            let limit: Duration =
                switch remaining {
                case ...Duration.zero: throw .unanswered
                default: remaining
                }
            let matched = try await AutomationError.catching { try await target.read(in: process, via: client, timeout: min(limit, timeout), condition.matches) }
            return switch matched {
            case let matched?: matched
            case nil: throw .secureField
            }
        }
        let ended: @Sendable () -> AutomationError = {
            switch Task.isCancelled {
            case true: .cancelled
            case false: .system(.noSuchProcess)
            }
        }
        let reached: Bool? = try await Task.withDeadline(in: deadline, clock: clock) { () async throws(AutomationError) -> Bool in
            try await Task.race { () async throws(AutomationError) -> Bool in
                try await source.withNotifications(notifications, bufferingPolicy: .bufferingNewest(1), mapping: AutomationError.init) { updates async throws(AutomationError) in
                    do {
                        return switch try await read() {
                        case true: true
                        case false: try await merge(updates.map { _ in () }, host, polling).contains { _ in try await read() }
                        }
                    } catch { throw AutomationError(error) }
                }
            } against: {
                _ = await stopped.first { _ in true }
                return .failure(ended())
            }
        }
        switch reached {
        case true?: break
        case false?: throw ended()
        case nil: throw .unanswered
        }
        try requireOpen()
    }
}
