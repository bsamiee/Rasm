internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import Dispatch
internal import Encoding
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

final class InputOutputSession {
    private struct Hold {
        let id = UUID()
        var modifiers: Set<Modifier> = []
        var trigger: Trigger?
        let finish: @MainActor (InputOutputSession, Session?, CGScrollPhase) throws(ActionError) -> Void
    }

    private var held: OrderedDictionary<UUID, Hold> = [:]
    private var fallback = HeldKeys<UUID>()
    private var modifiers: Set<Modifier> { Set(held.values.lazy.flatMap(\.modifiers)) }
    private let source: Result<CGEventSource, PointerError> = Result { () throws(PointerError) in try CGEventSource.synthetic(taggedWith: Motion.tag, pointsPerLine: Motion.pointsPerLine) }

    func type(_ invocation: Actions.Invocation) async throws(ActionError) {
        let (context, session) = (invocation.context, invocation.session)
        let active = context.modifiers.union(modifiers)
        let strokes: [Stroke]
        let sustain: Bool
        switch invocation.action {
        case .key(let chord):
            let combined = KeyChord(chord.key, chord.modifiers.union(active))
            strokes = try Result { try combined.strokes(on: KeyboardLayout.current()) }.mapError { ActionError.failed(invocation.action, $0) }.get()
            sustain = true
        case .text(let text?):
            let flags = CGEventFlags(active)
            strokes = Stroke.typing(text.rawValue).map { Stroke(code: $0.code, flags: $0.flags.union(flags), text: $0.text) }
            sustain = false
        default: throw .unavailable(invocation.action)
        }
        try await strokes.enumerated().async.forEach { offset, stroke async throws(ActionError) in
            try ActionError.checkCancellation()
            try await self.post(
                .keyCode(stroke.code), down: self.key(stroke, down: true), up: self.key(stroke, down: false), flags: stroke.flags.union(context.flags), context,
                sustain: sustain && offset == strokes.count - 1, in: session)
        }
    }

    func click(_ button: MouseButton, count: Int, for invocation: Actions.Invocation) async throws(ActionError) {
        let context: ActionContext =
            switch count {
            case 1: invocation.context
            default: .init(press: invocation.context.press, flags: invocation.context.flags)
            }
        let point = try ActionError.require(context.location ?? CGEvent(source: nil)?.location, or: .pointer)
        try ActionError.require(count > 0, .unavailable(invocation.action))
        let flags = pointerFlags(for: invocation)
        let source = try source.mapError { ActionError.failed(invocation.action, $0) }.get()
        try await (1...count).async.forEach { index async throws(ActionError) in
            try ActionError.checkCancellation()
            do {
                let down = try source.mouseEvent(button, .down, at: point, clickCount: Int64(index))
                let up = try source.mouseEvent(button, .up, at: point, clickCount: Int64(index))
                try await self.post(.button(button), down: down, up: up, flags: flags, context, sustain: count == 1, in: invocation.session)
            } catch { throw ActionError(error, during: invocation.action) }
        }
    }

    func move(_ vector: SIMD2<Double>, for invocation: Actions.Invocation) async throws(ActionError) {
        let flags = pointerFlags(for: invocation)
        try await motion(invocation.context, in: invocation.session, update: { owner, _ throws(ActionError) in try owner.move(vector, flags: flags) })
    }

    func scroll(_ vector: SIMD2<Double>, for invocation: Actions.Invocation) async throws(ActionError) {
        let flags = pointerFlags(for: invocation)
        try await motion(
            invocation.context, in: invocation.session, finish: { owner, phase throws(ActionError) in try owner.scroll(.zero, phase, flags) },
            update: { owner, phase throws(ActionError) in try owner.scroll(vector, phase, flags) })
    }

    private func pointerFlags(for invocation: Actions.Invocation) -> CGEventFlags { invocation.context.flags.union(CGEventFlags(modifiers)) }

    // --- [LIFETIME]

    func release(_ press: UUID, in session: Session?, phase: CGScrollPhase = .ended) throws(ActionError) { try held.removeValue(forKey: press)?.finish(self, session, phase) }

    func releaseAll(in session: Session?) { held.keys.reversed().forEach { press in do { try release(press, in: session, phase: .cancelled) } catch { session?.report(error) } } }

    private func hold(_ value: Hold, _ context: ActionContext, sustain: Bool, in session: Session) async throws(ActionError) {
        let press = context.press
        switch (context.edge, context.hold) {
        case (.down, .zero) where sustain: held[press] = value
        case (_, ...Duration.zero): try value.finish(self, session, .ended)
        default:
            held[press] = value
            do { try await Task.sleep(for: context.hold) } catch {
                try ActionError.require(held[press]?.id == value.id, .cancelled)
                try release(press, in: session, phase: .cancelled)
                throw .cancelled
            }
            try ActionError.require(held[press]?.id == value.id, .cancelled)
            try release(press, in: session)
        }
    }

    // --- [KEYBOARD]

    func press(_ requested: Set<Modifier>, for invocation: Actions.Invocation) async throws(ActionError) {
        let (context, session) = (invocation.context, invocation.session)
        let flags = context.modifiers.union(requested)
        try ActionError.require(!flags.isEmpty, .unavailable(invocation.action))
        switch (context.edge, session.keyboard.emit(.modifiers(requested), for: context)) {
        case (.up, _), (.cancel, _): try invocation.release()
        case (.down, true), (.pulse, true), (.change, true): return
        case (.down, false), (.pulse, false), (.change, false):
            let press = context.press
            try change(flags, for: press)
            let value = Hold(modifiers: flags) { owner, _, _ throws(ActionError) in try owner.change([], for: press) }
            try await hold(value, context, sustain: true, in: session)
        }
    }

    private func change(_ flags: Set<Modifier>, for press: UUID) throws(ActionError) {
        var next = fallback
        let changes = next.replace(Modifier.allCases.filter(flags.contains).map(\.usage), for: press)
        let events = try changes.map { change throws(ActionError) in
            let (usage, down) =
                switch change {
                case .pressed(let usage): (usage, true)
                case .released(let usage): (usage, false)
                }
            let modifier = try ActionError.require(Modifier(usage: usage), or: .unavailable(.modifiers(flags)))
            return try key(Stroke(code: modifier.key.code), down: down)
        }
        fallback = next
        let combined = CGEventFlags(modifiers).union(next.flags)
        events.forEach { $0.deliver(combined) }
    }

    private func key(_ stroke: Stroke, down: Bool) throws(ActionError) -> CGEvent {
        let source = try source.mapError { _ in ActionError.key(stroke.code) }.get()
        let event = try ActionError.require(CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: down), or: .key(stroke.code))
        let units: [UInt16]? =
            switch stroke.text {
            case .unicode(let text) where stroke.code == Key.unmappedCode: Array(text.utf16)
            case .deadKey, .unicode, nil: nil
            }
        units?.write(to: event)
        return event
    }

    private func post(_ trigger: Trigger, down: CGEvent, up: CGEvent, flags: CGEventFlags, _ context: ActionContext, sustain: Bool, in session: Session) async throws(ActionError) {
        let event: CGEvent?
        switch (trigger, held.values.contains { $0.trigger == trigger }) {
        case (.button, true): event = nil
        case (.keyCode, true):
            down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            event = down
        default: event = down
        }
        event?.deliver(flags)
        let value = Hold(trigger: trigger) { owner, _, _ in
            let final: CGEvent? =
                switch owner.held.values.first(where: { $0.trigger == trigger }) {
                case .some: nil
                case nil: up
                }
            final?.location =
                switch (trigger, sustain) {
                case (.button, true): CGEvent(source: nil)?.location ?? up.location
                default: up.location
                }
            final?.deliver(flags)
        }
        try await hold(value, context, sustain: sustain, in: session)
    }

    // --- [POINTER]

    private func motion(
        _ context: ActionContext, in session: Session, finish: (@MainActor (InputOutputSession, CGScrollPhase) throws(ActionError) -> Void)? = nil,
        update: @escaping @MainActor (InputOutputSession, CGScrollPhase) throws(ActionError) -> Void
    ) async throws(ActionError) {
        let press = context.press
        try release(press, in: session, phase: .cancelled)
        let display: FramePacer.Target? =
            switch context.hold {
            case ...Duration.zero where context.edge != .down: nil
            default: try ActionError.require(FramePacer.Target.best(for: nil), or: .pointer)
            }
        try update(self, .began)
        switch display {
        case let target?:
            let frames = FramePacer { [weak self, weak session] _ in
                do { try self?.advance(update) } catch {
                    session?.report(error)
                    do { try self?.release(press, in: session, phase: .cancelled) } catch { session?.report(error) }
                }
            }
            frames.attach(to: target)
            let value = Hold { owner, _, phase throws(ActionError) in
                frames.stop()
                try finish?(owner, phase)
            }
            try await hold(value, context, sustain: true, in: session)
        case nil: try finish?(self, .ended)
        }
    }

    private func advance(_ update: (InputOutputSession, CGScrollPhase) throws(ActionError) -> Void) throws(ActionError) { try update(self, .changed) }

    private func move(_ vector: SIMD2<Double>, flags: CGEventFlags) throws(ActionError) {
        let point = try ActionError.require(CGEvent(source: nil)?.location, or: .pointer)
        let button = held.values.reversed().firstNonNil { $0.trigger?[case: \.button] }
        let event: CGEvent
        do {
            let source = try source.get()
            event =
                switch button {
                case let button?: try source.mouseEvent(button, .dragged, at: point)
                case nil: try PointerError.require(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left), or: .eventCreation)
                }
        } catch { throw ActionError(error, during: .move(vector)) }
        _ = event.rewritePointer(from: point, by: vector)
        event.deliver(flags)
    }

    private func scroll(_ vector: SIMD2<Double>, _ phase: CGScrollPhase, _ flags: CGEventFlags) throws(ActionError) {
        let action = ActionValue.scroll(vector)
        let x = try ActionError.require(Int64(exactly: vector.x.rounded()), or: .unavailable(action))
        let y = try ActionError.require(Int64(exactly: vector.y.rounded()), or: .unavailable(action))
        do { try source.get().postScroll(SIMD2(x, y), phase: .direct(phase), flags: flags) } catch { throw ActionError(error, during: action) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element == UInt16 { fileprivate func write(to event: CGEvent) { unsafe event.keyboardSetUnicodeString(stringLength: count, unicodeString: self) } }

extension CGEvent {
    fileprivate func deliver(_ modifiers: CGEventFlags) {
        flags = modifiers
        timestamp = DispatchTime.now().uptimeNanoseconds
        post(tap: .cgSessionEventTap)
    }
}
