internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class MenuKeyTracker {
    private struct Observation {
        let event: NSEvent
        let keys: PhysicalKeys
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
        default: break
        }
        isListening = active && monitors != nil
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
        case let pair? where pair === monitors: break
        default: return false
        }
        let passed = pending?.event === event
        commit(pending.take())
        let current = passed || pair !== monitors ? nil : observation(of: event)
        commit(current)
        return current?.claim != nil
    }

    private func drain(_ pair: Monitors?) {
        sequence(state: ()) { [self] _ -> Observation? in
            switch pair {
            case let pair? where pair === monitors && pair.stop != nil: break
            default: return nil
            }
            let event = operations.nextEvent(false)
            switch event {
            case let event? where pending?.event === event: return nil
            case _ where pending != nil: return pending.take()
            default:
                let observed = event.flatMap(observation(of:))
                pending = observed?.claim == nil ? observed : nil
                return observed?.claim != nil && operations.nextEvent(true) === event ? observed : nil
            }
        }.forEach { observed in commit(observed) }
    }

    // --- [CLAIMS]

    private func observation(of event: NSEvent) -> Observation? {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged: break
        default: return nil
        }
        var next = keys
        let key = event.keyCode
        next.updateModifiers(keyCode: key, flags: event.modifierFlags, isFlagsChanged: event.type == .flagsChanged)
        let prior = event.type == .keyDown && !event.isARepeat ? next.hardwareKey(for: key).flatMap { claims[$0] } : nil
        let claim: (GlobalHotKey.Phase, SystemShortcut)?
        switch event.type {
        case .keyDown where event.isARepeat: claim = next.hardwareKey(for: key).flatMap { claims[$0] }.map { (.repeated, $0) }
        case .keyDown:
            _ = prior == nil ? nil : next.release(key)
            let pressed = next.press(key) && isListening ? SystemShortcut(event: event, functionHeld: next.modifiers.contains(.function)) : nil
            claim = pressed.flatMap { pressed in [pressed, pressed.ignoringCapsLock].first(where: accepts) }.map { (.pressed, $0) }
        case .keyUp: claim = next.release(key).flatMap { claims[$0] }.map { (.released, $0) }
        default: claim = nil
        }
        return Observation(event: event, keys: next, prior: prior, claim: claim)
    }

    private func commit(_ observed: Observation?) {
        switch observed {
        case let observed?:
            keys = observed.keys
            switch observed.prior {
            case let prior?: claims[prior.keyCode] = nil
            case nil where observed.claim == nil: return
            case nil: break
            }
            switch observed.claim {
            case (let phase, let shortcut)?: claims[shortcut.keyCode] = phase == .released ? nil : shortcut
            case nil: break
            }
            track(isListening)
            send(observed.prior, observed.claim)
        case nil: break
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
