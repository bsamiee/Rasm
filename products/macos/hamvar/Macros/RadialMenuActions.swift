internal import AppKit
internal import CasePaths
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Observation
internal import SwiftUI
internal import Tagged
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class RadialMenuActions {
    let session: RadialMenuSession<UUID>
    nonisolated let input: RadialMenuInput<UUID>
    private let presentation = ActionRun()
    private var actions: [UUID: ActionRun] = [:]
    private var press: UUID?
    private var targets: Set<ActionValue.Level> = []

    init() {
        let menu = RadialMenuSession<UUID>(theme: .panel, events: .owner)
        session = menu
        input = RadialMenuInput(menu)
    }

    func interrupt() {
        presentation.cancel()
        exchange(&actions, with: [:]).values.forEach { $0.cancel() }
        input.end()
    }

    func finishEditing(_ target: ActionValue.Level? = nil) async throws(ActionError) {
        switch target {
        case let level? where targets.contains(level):
            presentation.cancel()
            await presentation.settled()
        case .some, nil: _ = await Observations { [self] in session.isPresented || !presentation.isRunning }.contains(true)
        }
        try ActionError.checkCancellation()
    }

    // --- [PRESENTATION]

    func receive(_ event: ActionContext, in session: Session, application: String?) async throws(ActionError) {
        switch event.edge {
        case .cancel where event.press == press: presentation.cancel()
        case .up where event.press == press:
            press = nil
            self.session.send(.release)
        case .down where press != nil || self.session.isPresented, .pulse where press != nil || self.session.isPresented: presentation.cancel()
        case .down, .pulse:
            await presentation.settled()
            try ActionError.checkCancellation()
            try ActionError.require(!presentation.isRunning, .cancelled)
            open(event, in: session, application: application)
        case .up, .cancel, .change: return
        }
    }

    private func open(_ event: ActionContext, in session: Session, application: String?) {
        let settings = session.store.macros
        let (outline, center) = (settings.radialMenu.outline(in: application), settings.radialMenu.center)
        let pointer = NSEvent.mouseLocation
        let display = NSScreen.screens.screen(at: pointer)?.displayID ?? .main
        let threshold = session.store.snapshot.timing.dragDistance
        targets = Set(outline.rows.compactMap { $0.item.content[case: \.value]?.target })
        press = event.press
        presentation.start(.restartLatest) { [weak self, weak session, menu = self.session, targets, input] _ async throws(ActionError) -> [ActionValue] in
            defer {
                self?.targets = []
                self?.press = nil
            }
            let ending = try await menu.adjusting(
                targets, read: { target async throws(ActionError) in try await target.read(on: display) }, begin: { source async throws(WindowServerError) in try await source.beginEdit() },
                write: { edit, value async throws(WindowServerError) in _ = try await edit.apply(Float(ActionValue.Level.scale.fraction(of: value))) },
                finish: { edit, keep async throws(WindowServerError) in try await edit.finish(keeping: keep) }, failure: { ActionError($0, during: .radialMenu) }, report: { session?.report($0) }
            ) { levels async throws(ActionError) in
                try ActionError.checkCancellation()
                let invocation = RadialMenu<UUID>.Invocation { id in
                    outline[id]?.item.content[case: \.value].flatMap { value in
                        levels[value.target].map { edit in (value.target, edit, AdjustableAxis(value.target.kind.title, on: value.scale, unit: Text("%"))) }
                    }
                }
                let items = outline.radialItems { content in
                    switch content {
                    case .action(.radialMenu): (false, false)
                    case .value(let value): (levels[value.target] != nil, value.acceptsOnClick)
                    case .action(.sequence(let id)): (settings.entries[id: id.rawValue] != nil, false)
                    case .action, .empty, .submenu: (true, false)
                    }
                }
                input.begin(trigger: event.trigger, device: event.device)
                defer { input.end() }
                do throws(InterfaceError) {
                    return try await menu.present(
                        items, at: .point(pointer), centerRadius: center, isLatched: event.edge == .pulse || self?.press == nil, dragThreshold: threshold, invocation: invocation
                    ) { [weak session] id in
                        let content = outline[id]?.item.content ?? .empty
                        let level = content[case: \.value].flatMap { levels[$0.target]?.value }.map { ActionValue.Level.scale.fraction(of: $0) }
                        let name = session?.title(for: content) ?? content.label.title
                        let title = level.map { percent in Text("\(name) \(percent, format: .percent.precision(.fractionLength(0)))") } ?? Text(verbatim: name)
                        return RadialMenuLabel(title, icon: .symbol(.system(content.label.symbol)), isEmpty: content.is(\.empty), level: level)
                    }
                } catch { throw ActionError(error, during: .radialMenu) }
            }
            return switch ending {
            case .chosen(let id): [outline[id]?.item.content[case: \.action]].compactMap(\.self)
            case .adjusted, .cancelled: []
            }
        } onSuccess: { [weak self, weak session] actions in
            actions.forEach { self?.perform($0, in: event, with: session) }
        } onFailure: { [weak session] error in
            session?.report(error)
        }
    }

    private func perform(_ action: ActionValue, in event: ActionContext, with session: Session?) {
        let (id, run) = (UUID(), ActionRun())
        let pulse = ActionContext(target: event.target, location: event.location, hit: event.hit, flags: event.flags, device: event.device, trigger: event.trigger, event: event.event)
        actions[id] = run
        run.start { [weak self, weak session] _ async throws(ActionError) in
            defer { self?.actions[id] = nil }
            try await session?.actions.perform(action, in: pulse)
        } onFailure: { [weak session] error in
            session?.report(error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionValue.Level {
    @concurrent nonisolated func source(on display: Display.ID) async throws(ActionError) -> SystemLevel {
        do {
            return switch self {
            case .volume: .volume(try ActionError.require(AudioOutput.current, or: .level(self)))
            case .brightness: .brightness(.display(display))
            case .keyboard: .brightness(try ActionError.require(Backlight.keyboards.first, or: .level(self)))
            }
        } catch { throw ActionError(error, during: .radialMenu) }
    }

    @concurrent nonisolated func read(on display: Display.ID) async throws(ActionError) -> (source: SystemLevel, value: Double)? {
        let source = try await source(on: display)
        return source.fraction.map { (source, Self.scale.value(at: Double($0))) }
    }
}
