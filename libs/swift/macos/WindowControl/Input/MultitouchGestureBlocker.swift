internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import Synchronization
internal import KeyLayout

// --- [SERVICES] ------------------------------------------------------------------------

final class MultitouchGestureBlocker: Sendable {
    private struct Pending: Sendable {
        let data: Data
        let timestamp: Duration
        let deadline: ContinuousClock.Instant
        let location: CGEventTapLocation
    }

    private struct State: Sendable {
        var held: [Pending] = []
        var lastGesture: Duration?
        var worker: Task<Void, Never>?
    }

    private let policy: SystemGestureFilterPolicy
    private let clock = ContinuousClock()
    private let marker = Int64.random(in: Int64.min...Int64.max)
    private let state = Mutex(State())

    init(policy: SystemGestureFilterPolicy) {
        self.policy = policy
    }

    deinit {
        stop()
    }

    func isReplay(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    func replay(_ data: Data, at location: CGEventTapLocation) {
        guard !isSecureInputEnabled(), let event = CGEvent(withDataAllocator: nil, data: data as CFData) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: location)
    }

    func hold(_ event: CGEvent, sample: TapEventSample, at location: CGEventTapLocation) -> Bool {
        guard policy.isEnabled, !isSecureInputEnabled(),
            case .systemGesture(let type, let subtype) = sample.kind,
            type == SystemGestureFilter.gestureEventRawValue,
            SystemGestureFilter.dockControlSubtypes.contains(subtype),
            let data = event.data
        else { return false }
        let pending = Pending(
            data: data as Data,
            timestamp: sample.timestamp,
            deadline: clock.now.advanced(by: policy.holdDuration),
            location: location,
        )
        state.withLock { current in
            guard current.lastGesture.map({ timestamp in absDistanceBetween(timestamp, and: pending.timestamp) <= policy.holdDuration }) != true else { return }
            current.held.append(pending)
            if current.worker == nil {
                current.worker = Task { [weak self] in await self?.drain() }
            }
        }
        return true
    }

    func recordAppGesture(at timestamp: Duration) {
        state.withLock { current in
            current.lastGesture = timestamp
            current.held.removeAll { pending in
                absDistanceBetween(timestamp, and: pending.timestamp) <= policy.holdDuration
            }
        }
    }

    func stop() {
        state.withLock { current in
            current.worker?.cancel()
            current.worker = nil
            current.held.removeAll()
            current.lastGesture = nil
        }
    }

    private func absDistanceBetween(_ first: Duration, and second: Duration) -> Duration {
        max(first, second) - min(first, second)
    }

    private func drain() async {
        while !Task.isCancelled {
            let next = state.withLock { current -> Pending? in
                guard let pending = current.held.first else {
                    current.worker = nil
                    return nil
                }
                return pending
            }
            guard let next else { return }
            do {
                try await clock.sleep(until: next.deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let due = state.withLock { current -> [Pending] in
                let deadline = clock.now
                let count = current.held.prefix { pending in pending.deadline <= deadline }.count
                let ready = Array(current.held.prefix(count))
                current.held.removeFirst(count)
                return ready
            }
            guard !isSecureInputEnabled() else { continue }
            for pending in due where !Task.isCancelled {
                guard !isSecureInputEnabled(),
                    state.withLock({ current in
                        current.lastGesture.map { timestamp in absDistanceBetween(timestamp, and: pending.timestamp) <= policy.holdDuration }
                    }) != true
                else { continue }
                replay(pending.data, at: pending.location)
            }
        }
    }
}
