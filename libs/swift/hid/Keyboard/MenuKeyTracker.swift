internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class MenuKeyTracker {
    private struct Claim {
        let phase: GlobalHotKey.Phase
        let key: CGKeyCode
        let shortcut: SystemShortcut
    }

    var isTracking = false { didSet { settle() } }

    private let operations: HotKeyDispatcher.Operations
    private let accepts: @MainActor (SystemShortcut) -> Bool
    private let send: @MainActor (GlobalHotKey.Phase, SystemShortcut) -> Void
    private var keys = PhysicalKeys()
    private var claims: [CGKeyCode: SystemShortcut] = [:] { didSet { settle() } }
    private var isWatching = false
    private var stop: (@MainActor () -> Void)?

    init(operations: HotKeyDispatcher.Operations, accepts: @escaping @MainActor (SystemShortcut) -> Bool, send: @escaping @MainActor (GlobalHotKey.Phase, SystemShortcut) -> Void) {
        (self.operations, self.accepts, self.send) = (operations, accepts, send)
    }

    isolated deinit { stop?() }

    var isListening: Bool { isTracking && stop != nil }

    // --- [MONITORS]

    private func settle() {
        let isNeeded = isTracking || !claims.isEmpty
        switch (exchange(&isWatching, with: isNeeded), isNeeded) {
        case (false, true): stop = installed()
        case (true, false):
            keys = PhysicalKeys()
            stop.take()?()
        default: return
        }
    }

    private func installed() -> (@MainActor () -> Void)? {
        let local = operations.local { [weak self] event in self?.takes(event) == true }
        let tracking = local.flatMap { _ in operations.tracking { [weak self] in self?.drain() } }
        switch (local, tracking) {
        case (let local?, let tracking?):
            return {
                local()
                tracking()
            }
        case (let local, _):
            local?()
            return nil
        }
    }

    private func takes(_ event: NSEvent) -> Bool { claim(on: event).map(take) != nil }
    private func drain() { sequence(state: ()) { [self] _ in operations.nextEvent(false).flatMap(claim(on:)).flatMap { claim in operations.nextEvent(true).map { _ in claim } } }.forEach(take) }

    // --- [CLAIMS]

    private func claim(on event: NSEvent) -> Claim? {
        func held(_ phase: GlobalHotKey.Phase, _ key: CGKeyCode?) -> Claim? { key.flatMap { key in claims[key].map { shortcut in Claim(phase: phase, key: key, shortcut: shortcut) } } }
        keys.updateModifiers(keyCode: Modifier.function.key.code, flags: operations.heldModifiers(), isFlagsChanged: true)
        switch event.type {
        case .keyDown where event.isARepeat: return held(.repeated, keys.hardwareKey(for: event.keyCode))
        case .keyDown:
            [held(.released, keys.release(event.keyCode))].compactMap(\.self).forEach(take)
            keys.press(event.keyCode)
            let pressed = isTracking ? SystemShortcut(event: event, functionHeld: keys.modifiers.contains(.function)) : nil
            return pressed.flatMap { pressed in [pressed, pressed.ignoringCapsLock].first(where: accepts) }.map { shortcut in Claim(phase: .pressed, key: event.keyCode, shortcut: shortcut) }
        case .keyUp: return held(.released, keys.release(event.keyCode))
        default: return nil
        }
    }

    private func take(_ claim: Claim) {
        claims[claim.key] = claim.phase == .released ? nil : claim.shortcut
        send(claim.phase, claim.shortcut)
    }

    // --- [CLEANUP]

    func cancel() {
        keys.releaseAll()
        claims.removeAll()
    }
}
