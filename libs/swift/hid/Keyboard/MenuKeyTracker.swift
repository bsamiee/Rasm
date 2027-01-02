internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class MenuKeyTracker {
    private struct Observation {
        let event: NSEvent
        let keys: PhysicalKeys
        let claims: [CGKeyCode: SystemShortcut]
        let prior: SystemShortcut?
        let claim: (phase: GlobalHotKey.Phase, shortcut: SystemShortcut)?
    }

    @MainActor private final class Monitors {
        var stop: (@MainActor () -> Void)?

        isolated deinit { stop?() }
    }

    private(set) var isListening = false

    private let operations: HotKeyDispatcher.Operations
    private let accepts: @MainActor (SystemShortcut) -> Bool
    private let send: @MainActor (SystemShortcut?, (GlobalHotKey.Phase, SystemShortcut)?) -> Void
    private var keys = PhysicalKeys()
    private var pending: Observation?
    private var claims: [CGKeyCode: SystemShortcut] = [:]
    private var monitors: Monitors?

    init(operations: HotKeyDispatcher.Operations, accepts: @escaping @MainActor (SystemShortcut) -> Bool, send: @escaping @MainActor (SystemShortcut?, (GlobalHotKey.Phase, SystemShortcut)?) -> Void) {
        (self.operations, self.accepts, self.send) = (operations, accepts, send)
    }

    // --- [MONITORS]

    func track(_ active: Bool) {
        defer { isListening = active && monitors != nil }
        switch (monitors, active || !claims.isEmpty) {
        case (nil, true):
            keys = PhysicalKeys(modifiers: operations.heldModifiers())
            let pair = Monitors()
            pair.stop = installed(pair)
            monitors = pair.stop == nil ? nil : pair
        case (let pair?, false):
            pending = nil
            keys = PhysicalKeys()
            monitors = nil
            pair.stop.take()?()
        default: return
        }
    }

    private func installed(_ pair: Monitors) -> (@MainActor () -> Void)? {
        operations.local { [weak self, weak pair] event in self?.takes(event, from: pair) == true }.flatMap { local in
            switch operations.tracking({ [weak self, weak pair] in self?.drain(pair) }) {
            case let tracking?:
                return { @MainActor in
                    local()
                    tracking()
                }
            case nil:
                local()
                return nil
            }
        }
    }

    private func takes(_ event: NSEvent, from pair: Monitors?) -> Bool {
        switch pair {
        case let pair? where pair === monitors:
            let passed = pending?.event === event
            commit(pending.take())
            let current = passed || pair !== monitors ? nil : observation(of: event)
            commit(current)
            return current?.claim != nil
        default: return false
        }
    }

    private func drain(_ pair: Monitors?) {
        sequence(state: ()) { [self] _ -> Observation? in
            switch pair {
            case let pair? where pair === monitors && pair.stop != nil:
                let event = operations.nextEvent(false)
                switch event {
                case let event? where pending?.event === event: return nil
                case _ where pending != nil: return pending.take()
                default:
                    let observed = event.flatMap(observation(of:))
                    pending = observed?.claim == nil ? observed : nil
                    return observed?.claim != nil && operations.nextEvent(true) === event ? observed : nil
                }
            default: return nil
            }
        }.forEach { commit($0) }
    }

    // --- [CLAIMS]

    private func observation(of event: NSEvent) -> Observation? {
        var next = keys
        var updated = claims
        let key: CGKeyCode
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged: key = event.keyCode
        default: return nil
        }
        next.updateModifiers(keyCode: key, flags: event.modifierFlags, isFlagsChanged: event.type == .flagsChanged)
        let prior: SystemShortcut?
        let claim: (GlobalHotKey.Phase, SystemShortcut)?
        switch event.type {
        case .keyDown where event.isARepeat:
            prior = nil
            claim = next.hardwareKey(for: key).flatMap { claims[$0] }.map { (.repeated, $0) }
        case .keyDown:
            prior = next.hardwareKey(for: key).flatMap { updated.removeValue(forKey: $0) }
            let pressed = next.press(key, replacing: prior != nil) && isListening ? SystemShortcut(event: event, functionHeld: next.modifiers.contains(.function)) : nil
            claim = pressed.flatMap { pressed in [pressed, pressed.ignoringCapsLock].first(where: accepts) }.map { (.pressed, $0) }
            updated[key] = claim?.1
        case .keyUp:
            prior = nil
            claim = next.release(key).flatMap { updated.removeValue(forKey: $0) }.map { (.released, $0) }
        default: (prior, claim) = (nil, nil)
        }
        return Observation(event: event, keys: next, claims: updated, prior: prior, claim: claim)
    }

    private func commit(_ observed: Observation?) {
        switch observed {
        case nil: return
        case let event? where event.prior == nil && event.claim == nil: keys = event.keys
        case let event?:
            (keys, claims) = (event.keys, event.claims)
            track(isListening)
            send(event.prior, event.claim)
        }
    }

    // --- [CLEANUP]

    func cancel() {
        pending = nil
        keys = isListening ? PhysicalKeys(modifiers: operations.heldModifiers()) : PhysicalKeys()
        claims.removeAll()
        track(isListening)
    }
}
