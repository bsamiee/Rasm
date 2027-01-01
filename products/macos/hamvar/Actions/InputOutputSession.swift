internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Foundation
internal import InputMapping
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

final class InputOutputSession {
    private enum Hold {
        case virtual(Set<Modifier>)
        case modifiers(Set<Modifier>)
        case event(InputTrigger, CGEvent)
        case motion(Task<Void, Never>, scrolling: CGEventFlags?)

        var modifiers: Set<Modifier> {
            switch self {
            case .virtual(let flags), .modifiers(let flags): flags
            default: []
            }
        }

        func holds(_ trigger: InputTrigger) -> Bool {
            switch self {
            case .event(let input, _): input == trigger
            default: false
            }
        }
    }

    private var held: OrderedDictionary<UUID, Hold> = [:]
    private var sticky: [UUID: Set<Modifier>] = [:]
    private let source: CGEventSource? = {
        let source = CGEventSource(stateID: .privateState)
        source?.userData = Motion.tag
        source?.localEventsSuppressionInterval = 0
        source?.pixelsPerLine = Motion.pointsPerLine
        return source
    }()

    private var fallback = HeldKeys<UUID>()

    func send(_ action: ActionValue, _ context: ActionContext, in session: Session) async throws(ActionError) {
        let press = context.press
        let sustained = context.edge == .down && context.hold == .zero
        let modifiers = context.modifiers.union(held.values.lazy.flatMap(\.modifiers))
        switch action {
        case .sticky(let flags):
            try ActionError.require(!flags.isEmpty, .unavailable(action))
            switch sticky.first(where: { $0.value == flags }) {
            case let existing?:
                sticky[existing.key] = nil
                session.indicators.dismiss(existing.key)
            case nil:
                sticky[press] = flags
                session.indicators.layer(flags.symbols, for: press)
            }
        case .capsLockLED(let enabled): try ActionError.require(session.keyboard.setCapsLockLED(enabled), .unavailable(action))
        case .usage, .modifiers:
            let key = action[case: \.usage].map { HIDUsage(page: $0.page, usage: $0.usage) }
            let physical = key.flatMap(Modifier.flags(for:))
            let latched = key != nil && physical == nil ? Set(sticky.values.joined()) : []
            let flags = context.modifiers.union(action[case: \.modifiers] ?? []).union(latched)
            let usages = Modifier.allCases.filter(flags.contains).map(\.usage) + [key].compactMap(\.self)
            try ActionError.require(!usages.isEmpty, .unavailable(action))
            switch key {
            case _ where session.keyboard.hold(usages, for: press):
                held[press] = .virtual(flags.union(physical?.modifiers ?? []))
                switch key {
                case .some where !latched.isEmpty: clearSticky(in: session)
                default: break
                }
            case nil: try change(flags, for: press)
            case .some: throw .unavailable(action)
            }
            try await complete(context, sustain: sustained, in: session)
        case .key(let chord):
            let combined = KeyChord(chord.key, chord.modifiers.union(modifiers).union(sticky.values.joined()))
            let strokes = try Result { try combined.strokes(on: KeyboardLayout.current()) }.mapError { ActionError.failed(action, $0) }.get()
            clearSticky(in: session)
            try await type(strokes, context, sustain: sustained, in: session)
        case .text(let text):
            let flags = CGEventFlags(modifiers.union(consumeSticky(in: session)))
            let strokes = Stroke.typing(text).map { Stroke(code: $0.code, flags: $0.flags.union(flags), text: $0.text) }
            try await type(strokes, context, sustain: false, in: session)
        case .click(let button, let count):
            let point = try ActionError.require(context.location ?? CGEvent(source: nil)?.location, or: .pointer)
            let flags = CGEventFlags(modifiers.union(consumeSticky(in: session)))
            try ActionError.require(count > 0, .unavailable(action))
            try await (1...count).async.forEach { index async throws(ActionError) in
                try ActionError.checkCancellation()
                @MainActor func event(_ type: CGEventType) throws(ActionError) -> CGEvent {
                    let made = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button.cgMouseButton)
                    let event = try ActionError.require(made, or: .unavailable(action))
                    event.setIntegerValueField(.mouseEventClickState, value: Int64(index))
                    return event
                }
                try await post(.button(button), down: event(button.eventTypes.down), up: event(button.eventTypes.up), flags: flags, context, sustain: sustained && index == count, in: session)
            }
        case .move, .scroll:
            let flags = CGEventFlags(modifiers.union(consumeSticky(in: session)))
            try await motion(action, context, flags: flags, in: session)
        default: throw .unavailable(action)
        }
    }

    func release(_ press: UUID, in session: Session, cancelling: Bool = false) throws(ActionError) {
        switch sticky[press] {
        case .some where cancelling:
            sticky[press] = nil
            session.indicators.dismiss(press)
        default: break
        }
        switch held[press] {
        case .modifiers: try change([], for: press)
        case .virtual:
            held[press] = nil
            try ActionError.require(session.keyboard.hold([], for: press), .release(press))
        case .motion(let task, let flags):
            held[press] = nil
            task.cancel()
            switch flags {
            case let flags?: try scroll(.zero, phase: cancelling ? .cancelled : .ended, flags: flags)
            case nil: break
            }
        case .event(let trigger, let up):
            held[press] = nil
            switch trigger {
            case _ where held.values.contains(where: { $0.holds(trigger) }): break
            case .button:
                up.location = CGEvent(source: nil)?.location ?? up.location
                post(up, flags: up.flags)
            default: post(up, flags: up.flags)
            }
        case nil: break
        }
    }

    func releaseAll(in session: Session?) {
        switch session {
        case let owner?:
            held.keys.reversed().forEach { press in do { try release(press, in: owner, cancelling: true) } catch { owner.report(error) } }
            clearSticky(in: owner)
        case nil: break
        }
    }

    private func consumeSticky(in session: Session) -> Set<Modifier> {
        defer { clearSticky(in: session) }
        return Set(sticky.values.joined())
    }

    private func clearSticky(in session: Session) { exchange(&sticky, with: [:]).keys.forEach(session.indicators.dismiss) }

    private func change(_ flags: Set<Modifier>, for press: UUID) throws(ActionError) {
        var next = fallback
        let changes = next.replace(Modifier.allCases.filter(flags.contains).map(\.usage), for: press)
        let events = try changes.map { change throws(ActionError) in
            let (usage, down) =
                switch change {
                case .pressed(let usage): (usage, true)
                case .released(let usage): (usage, false)
                }
            let modifier = try ActionError.require(Modifier.allCases.first { $0.usage == usage }, or: .unavailable(.modifiers(flags)))
            let event = CGEvent(keyboardEventSource: source, virtualKey: modifier.key.code, keyDown: down)
            return try ActionError.require(event, or: .key(modifier.key.code))
        }
        fallback = next
        held[press] = flags.isEmpty ? nil : .modifiers(flags)
        let combined = CGEventFlags(Set(held.values.lazy.flatMap(\.modifiers)))
        events.forEach { post($0, flags: combined) }
    }

    private func type(_ strokes: [Stroke], _ context: ActionContext, sustain: Bool, in session: Session) async throws(ActionError) {
        try await strokes.enumerated().async.forEach { offset, stroke async throws(ActionError) in
            try ActionError.checkCancellation()
            try await post(
                .keyCode(stroke.code), down: key(stroke, down: true), up: key(stroke, down: false), flags: stroke.flags, context, sustain: sustain && offset == strokes.count - 1, in: session)
        }
    }

    private func post(_ trigger: InputTrigger, down: CGEvent, up: CGEvent, flags: CGEventFlags, _ context: ActionContext, sustain: Bool, in session: Session) async throws(ActionError) {
        let repeated = held.values.contains { $0.holds(trigger) }
        switch trigger {
        case .button where repeated: break
        case .keyCode where repeated:
            down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            post(down, flags: flags)
        default: post(down, flags: flags)
        }
        up.flags = flags
        held[context.press] = .event(trigger, up)
        try await complete(context, sustain: sustain, in: session)
    }

    private func complete(_ context: ActionContext, sustain: Bool, in session: Session) async throws(ActionError) {
        switch context.edge {
        case .down where sustain: return
        default:
            do { try await wait(context.hold) } catch {
                try release(context.press, in: session, cancelling: true)
                throw error
            }
            try ActionError.require(held[context.press] != nil, .cancelled)
            try release(context.press, in: session)
        }
    }

    private func key(_ stroke: Stroke, down: Bool) throws(ActionError) -> CGEvent {
        let event = try ActionError.require(CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: down), or: .key(stroke.code))
        switch stroke.text {
        case .unicode(let text) where stroke.code == Key.unmappedCode:
            let units = Array(text.utf16)
            unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        default: ()
        }
        return event
    }

    private func motion(_ action: ActionValue, _ context: ActionContext, flags: CGEventFlags, in session: Session) async throws(ActionError) {
        let press = context.press
        let scrolling: CGEventFlags? =
            switch action {
            case .scroll: flags
            default: nil
            }
        try release(press, in: session, cancelling: true)
        let sustained = context.edge == .down || context.hold > .zero
        let screen = sustained ? NSScreen.screens.screen(at: NSEvent.mouseLocation) ?? NSScreen.main : nil
        try ActionError.require(!sustained || screen != nil, .pointer)
        try shift(action, flags: flags, phase: .began)
        switch screen {
        case let screen?:
            let frames = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let link = DisplayLink(on: screen) { [ticks = frames.continuation] _, _ in ticks.yield() }
            let task = Task { [weak self, weak session] in
                defer { link.invalidate() }
                do throws(ActionError) {
                    try await frames.stream.forEach { _ async throws(ActionError) in
                        try ActionError.checkCancellation()
                        try self?.shift(action, flags: flags, phase: .changed)
                    }
                } catch .cancelled { return } catch {
                    switch session {
                    case let session?:
                        session.report(error)
                        do { try self?.release(press, in: session, cancelling: true) } catch { session.report(error) }
                    case nil: break
                    }
                }
            }
            held[press] = .motion(task, scrolling: scrolling)
            try await complete(context, sustain: context.hold == .zero, in: session)
        case nil:
            switch scrolling {
            case let flags?: try scroll(.zero, phase: .ended, flags: flags)
            case nil: break
            }
        }
    }

    private func shift(_ action: ActionValue, flags: CGEventFlags, phase: CGScrollPhase) throws(ActionError) {
        switch action {
        case .move(let vector):
            let point = try ActionError.require(CGEvent(source: nil)?.location, or: .pointer)
            let button = held.values.reversed().firstNonNil { hold -> MouseButton? in
                switch hold {
                case .event(.button(let button), _): button
                default: nil
                }
            }
            let made = CGEvent(mouseEventSource: source, mouseType: button?.eventTypes.dragged ?? .mouseMoved, mouseCursorPosition: point, mouseButton: button?.cgMouseButton ?? .left)
            let event = try ActionError.require(made, or: .unavailable(action))
            _ = event.rewritePointer(from: point, by: CGVector(dx: vector.x, dy: vector.y))
            post(event, flags: flags)
        case .scroll(let vector): try scroll(vector, phase: phase, flags: flags)
        default: throw .unavailable(action)
        }
    }

    private func scroll(_ vector: SIMD2<Double>, phase: CGScrollPhase, flags: CGEventFlags) throws(ActionError) {
        let action = ActionValue.scroll(vector)
        let x = try ActionError.require(Int64(exactly: vector.x.rounded()), or: .unavailable(action))
        let y = try ActionError.require(Int64(exactly: vector.y.rounded()), or: .unavailable(action))
        let source = try ActionError.require(source, or: .unavailable(action))
        do { try source.postScroll(SIMD2(x, y), phase: .direct(phase), flags: flags) } catch { throw .failed(action, error) }
    }

    private func post(_ event: CGEvent, flags: CGEventFlags) {
        event.flags = flags
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.setIntegerValueField(.eventSourceUserData, value: Motion.tag)
        event.post(tap: .cgSessionEventTap)
    }

    private func wait(_ duration: Duration) async throws(ActionError) {
        switch duration {
        case ...Duration.zero: try ActionError.checkCancellation()
        default: do { try await Task.sleep(for: duration) } catch { throw .cancelled }
        }
    }
}
