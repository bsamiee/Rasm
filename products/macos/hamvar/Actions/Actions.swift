internal import AccessibilityControl
internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreAudio
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import NowPlaying
internal import Observation
internal import Processes
internal import Subprocess
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum ActionError: LocalizedError, CancellableError {
    case cancelled
    case unavailable(ActionValue)
    case recursion(UUID)
    case failed(ActionValue, any Error)
    case key(CGKeyCode)
    case release(UUID)
    case pointer
    case selection
    case window(CGPoint)
    case waitingForWindow(String)
    case level(ActionValue.Level)
    case pointerLock(PointerLockReleaseReason?)

    var errorDescription: String? {
        switch self {
        case .cancelled: "Action cancelled."
        case .unavailable(let action): "\(action.title) is unavailable."
        case .recursion(let id): "Macro \(id) calls itself."
        case .failed(let action, let cause): "\(action.title) failed. \(cause.localizedDescription)"
        case .key(let code): "Could not create a keyboard event for key \(code)."
        case .release: "Could not release the virtual keyboard output."
        case .pointer: "The pointer position is unavailable."
        case .selection: "The selected text or its field changed."
        case .window: "No matching window at the pointer."
        case .waitingForWindow(let app): "No window became available for \(app)."
        case .level(let target): "\(target.title) is unavailable."
        case .pointerLock: "Could not lock the pointer."
        }
    }
}

@Observable final class Actions {
    @ObservationIgnored private weak var session: Session?
    private var runs: [UUID: (press: UUID, run: ActionRun)] = [:]
    @ObservationIgnored private let output = InputOutputSession()
    private nonisolated let menu: RingSession

    var selectedStep: UUID?
    var selectedSlot: UUID?
    var application: String?
    var isShowingRing: Bool { menu.presented }

    func level(_ target: ActionValue.Level) async throws(ActionError) -> Double? {
        try await menu.finishEditing()
        return try RingLevels.read(target)
    }

    init() { menu = RingSession() }

    func attach(in session: Session) { self.session = session }

    func detach() {
        interrupt()
        session = nil
    }

    func interrupt() {
        exchange(&runs, with: [:]).values.forEach { $0.run.cancel() }
        menu.interrupt()
        output.releaseAll(in: session)
    }

    func preview() {
        Task.immediate { [weak session, menu, application] in
            do { try await menu.receive(.init(), in: ActionError.require(session, or: .cancelled), application: application) } catch ActionError.cancelled { return } catch { session?.report(error) }
        }
    }

    nonisolated func intercept(_ input: NormalizedInput) -> Bool { menu.intercept(input) }

    func isRunning(_ id: UUID) -> Bool { runs[id]?.run.isRunning == true }

    func cancel(_ id: UUID) { runs.removeValue(forKey: id)?.run.cancel() }

    var catalog: [ActionValue] {
        let available = session?.devices.all.filter(\.canToggleConnection) ?? []
        let (others, preferred) = available.partitioned { $0.id == session?.store.preferences.devices.favorite }
        let devices = preferred + others
        let connections = devices.map { device in device.isConnected ? ActionValue.disconnect(device.id.rawValue) : .connect(device.id.rawValue) }
        return ActionValue.commands + connections
    }

    // --- [DISPATCH]

    func perform(_ action: ActionValue, in context: ActionContext = .init()) async throws(ActionError) {
        let session = try ActionError.require(session, or: .cancelled)
        switch (action, context.edge) {
        case (.ring, _): try await menu.receive(context, in: session, application: session.motion.application)
        case (.message, .up), (.message, .cancel): session.indicators.dismiss(context.press)
        case (.sequence(let id), .cancel) where runs[id]?.press == context.press: cancel(id)
        case (_, .up), (_, .cancel): try output.release(context.press, in: session, cancelling: context.edge == .cancel)
        case (.sequence(let id), _):
            let macros = session.store.preferences.macros.entries
            let macro = try ActionError.require(macros[id: id]?.known, or: .unavailable(action))
            let run = runs[id]?.run ?? ActionRun()
            let started = run.start(macro.retrigger) { [weak self] _ async throws(ActionError) in
                let owner = try ActionError.require(self, or: .cancelled)
                try await owner.execute(macro.steps, from: macros, context: context, path: [id], in: session)
            } onCompletion: { [weak self, weak run] outcome in
                switch self?.runs[id] {
                case let active? where active.run === run: self?.runs[id] = nil
                default: break
                }
                switch outcome {
                case .failure(.cancelled)?, .success?, nil: break
                case .failure(let error)?: session.report(error)
                }
            }
            runs[id] = started && run.isRunning ? (context.press, run) : runs[id]
        default: try await deliver(action, context, in: session)
        }
    }

    private func execute(
        _ steps: [JSONDocument<Macro.Step>], from macros: IdentifiedArrayOf<JSONDocument<Macro>>, context: ActionContext, path: Set<UUID>, in session: Session
    ) async throws(ActionError) {
        try await steps.async.forEach { step async throws(ActionError) in
            try ActionError.checkCancellation()
            switch step.known.operation {
            case .action(let action, let target, let modifiers, let hold):
                let pulse = ActionContext(target: target ?? context.target, location: context.location, modifiers: context.modifiers.union(modifiers), hold: hold, device: context.device)
                switch action {
                case .sequence(let id):
                    try ActionError.require(!path.contains(id), .recursion(id))
                    let macro = try ActionError.require(macros[id: id]?.known, or: .unavailable(action))
                    try await execute(macro.steps, from: macros, context: pulse, path: path.union([id]), in: session)
                default: try await perform(action, in: pulse)
                }
            case .wait(let duration): do { try await Task.sleep(for: duration) } catch { throw .cancelled }
            case .onlyIf(let condition, let children): try await execute(session.input.matches(condition) ? children : [], from: macros, context: context, path: path, in: session)
            case .times(let count, let children):
                let iterations = children.isEmpty ? 0 : max(0, count)
                try await (0..<iterations).async.forEach { _ async throws(ActionError) in
                    try await execute(children, from: macros, context: context, path: path, in: session)
                    await Task.yield()
                }
            }
        }
    }

    private func deliver(_ action: ActionValue, _ context: ActionContext, in session: Session) async throws(ActionError) {
        try ActionError.checkCancellation()
        do {
            switch action {
            case .key, .usage, .modifiers, .sticky, .capsLockLED, .text, .click, .move, .scroll: try await output.send(action, context, in: session)
            case .variable(let name, let value): session.input.setVariable(name, to: value)
            case .message(let text): session.indicators.show(text, for: context.edge == .down ? context.press : nil)
            case .status: session.indicators.status()
            case .panel: session.navigation.open()
            case .configuration(let name): try await session.store.select(name: name)
            case .application(let bundle, let placement):
                let app = try ActionError.require(await Installation.read(bundleIdentifier: bundle), or: .unavailable(action))
                let timeout = await session.windows.settings.policy.windowReadinessTimeout
                let launched = try await app.open(within: timeout, stateRestoration: .system)
                switch placement {
                case let placement?: try await place(placement, for: launched, within: timeout, with: session.windows)
                case nil: break
                }
            case .file(let url), .url(let url): _ = try await Installation.open(url)
            case .shortcut(let shortcut):
                try ActionError.require(!shortcut.isEmpty, .unavailable(action))
                try await session.shortcuts(["run", shortcut]).output(.discarded)
            case .transformSelection(let shortcut):
                try ActionError.require(!shortcut.isEmpty, .unavailable(action))
                let run = session.shortcuts(["run", shortcut, "--output-type", UTType.utf8PlainText.identifier])
                try await AccessibilityClient.withClient { client async throws(any Error) in
                    let selection = try await client.focusedSelection()
                    let replacement = try await run.output(input: .string(selection.text))
                    try ActionError.checkCancellation()
                    try ActionError.require(await selection.replace(with: replacement), .selection)
                }
            case .command(let command):
                let shell = ProcessInfo.processInfo.environment["SHELL"].map { Executable.path(FilePath($0)) } ?? .name("sh")
                try await Configuration(executable: shell, arguments: ["-c", command], platformOptions: .session(shutDownWithin: session.devices.timing.request)).output(.discarded)
            case .window(let command): try await place(command, context, with: session.windows)
            case .inputSource(let id):
                let source = try ActionError.require(KeyboardLayout.InputSource.selectable.first { $0.id == id }, or: .unavailable(action))
                try source.select()
            case .system(let command): try await system(command, in: session)
            case .level(let kind, let value):
                try await menu.finishEditing(kind)
                try await RingLevels.set(value, on: kind)
            case .connect(let id), .disconnect(let id): try await session.devices.setConnected(action == .connect(id), for: .init(rawValue: id))
            case .muteInput:
                let controls = try AudioDevice.Route.input.current?.controls.get()
                let control = controls?.first { $0.direction == .input && $0.isMuted != nil }
                let muted = try ActionError.require(control?.isMuted?.get(), or: .unavailable(action))
                session.indicators.muted(try await AudioDevice.setInputMuted(!muted))
            case .sequence, .ring: throw ActionError.unavailable(action)
            }
        } catch where Task.isCancelled || error is CancellationError { throw .cancelled } catch let error as ActionError { throw error } catch { throw .failed(action, error) }
    }

    private func place(_ placement: WindowCommand.Placement, for app: RunningApplication, within timeout: Duration, with windows: WindowController) async throws(any Error) {
        let pid = app.process.pid
        let failure = ActionError.waitingForWindow(app.displayName)
        let id = try await Task.withDeadline(in: timeout, clock: ContinuousClock(), or: failure) { () async throws(ActionError) -> UUID in
            let instance = await windows.snapshots().compactMap { snapshot in
                snapshot.windows.lazy.filter { $0.pid == pid && $0.instance != nil && !$0.isHidden && !$0.isMinimized && !$0.isFullscreen }.min { candidate, current in
                    (candidate.stackingOrder, candidate.mruRank) < (current.stackingOrder, current.mruRank)
                }?.instance
            }.first { _ in true }
            try ActionError.checkCancellation()
            return try ActionError.require(instance, or: failure)
        }
        try ActionError.checkCancellation()
        try app.requireLive()
        _ = try await windows.execute(.place(placement), target: .instance(id: id))
    }

    private func place(_ command: WindowCommand, _ context: ActionContext, with windows: WindowController) async throws(any Error) {
        let targets: [WindowTarget]
        switch (context.target, command.requiresTargetWindow(shiftHeld: context.modifiers.contains(.shift))) {
        case (.focused, _), (_, false): targets = [.focused]
        case (.underPointer, true):
            let point = try ActionError.require(context.location ?? CGEvent(source: nil)?.location, or: .pointer)
            let selected: [WindowSnapshot]?
            switch try await windows.hit(at: point) {
            case .dockItem(let app?, let items):
                let matched = items.filter { $0.pid == app.process.pid && $0.instance != nil }
                try ActionError.require(!matched.isEmpty, .window(point))
                selected =
                    switch command {
                    case .system(.minimize): matched.filter { !$0.isMinimized }
                    case .system(.unminimize): matched.filter(\.isMinimized)
                    default: Array(matched.prefix(1))
                    }
            case .menuBar: selected = nil
            case .titleBar(let item, _), .content(let item), .control(let item), .window(let item): selected = [item]
            case .dockItem(nil, _), nil: throw ActionError.window(point)
            }
            targets = try selected?.map { item throws(ActionError) in .instance(id: try ActionError.require(item.instance, or: .window(point))) } ?? [.focused]
        }
        try await targets.async.forEach { target async throws(WindowControlError) in _ = try await windows.execute(command, target: target, modifiers: context.modifiers) }
    }

    private func system(_ command: ActionValue.System, in session: Session) async throws(any Error) {
        switch command {
        case .missionControl: try await perform(.key(.init(.special(.missionControl))))
        case .expose: try await perform(.key(.init(.special(.down), [.control])))
        case .screenshot: try await perform(.key(.init(Key("5"), [.command, .shift])))
        case .lock: try await perform(.key(.init(Key("q"), [.command, .control])))
        case .sleep: try SystemSleep.request()
        case .mute:
            try await menu.finishEditing(.volume)
            let output = try ActionError.require(AudioOutput.current, or: .level(.volume))
            _ = try await output.apply(.toggleMute)
        case .pause: try await session.playback.control(.pause)
        case .resume: try await session.playback.control(.resume)
        case .skipBack, .skipForward:
            let seconds = session.store.preferences.indicators.skip
            try await session.playback.control(.skip(by: .seconds(command == .skipBack ? -seconds : seconds)))
        }
    }

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    func shortcuts(_ arguments: Arguments) -> Configuration { Configuration(executable: .name("shortcuts"), arguments: arguments, platformOptions: .session(shutDownWithin: devices.timing.request)) }
}

extension ActionValue {
    static let commands: [Self] = { () -> [Self] in
        let windows = SystemWindowCommand.allCases.map { Self.window(.system(command: $0)) }
        let directions = Direction.allCases.map { Self.window(.display(.direction(direction: $0))) }
        let app: [Self] = [
            .panel, .ring, .status, .muteInput, .window(.display(.next)), .window(.display(.previous)), .window(.space(.next)), .window(.space(.previous)), .window(.moveToSpace(.next)),
            .window(.moveToSpace(.previous))
        ]
        return app + directions + windows + System.allCases.map(Self.system) + WindowCommandEntity.catalog.map { Self.window($0.command) }
    }().uniqued(on: \.self)
}
