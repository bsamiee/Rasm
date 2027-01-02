internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreGraphics
internal import Darwin
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Observation
internal import Processes
internal import Tagged
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable nonisolated enum ActionError: LocalizedError, CancellableError {
    case cancelled
    case unavailable(ActionValue)
    case recursion(UUID)
    case failed(ActionValue, any Error)
    case key(CGKeyCode)
    case pointer
    case level(ActionValue.Level)
    case pointerLock(PointerLockReleaseReason?)

    init(_ error: any Error, during action: ActionValue) {
        switch error {
        case _ where Task.isCancelled || error.isCancellation: self = .cancelled
        case let failure as Self: self = failure
        default: self = .failed(action, error)
        }
    }

    var isCancellation: Bool { self.is(\.cancelled) || self[case: \.failed]?.1.isCancellation == true }
    var failureReason: String? { self[case: \.failed]?.1.localizedDescription }

    var errorDescription: String? {
        let message: String.LocalizationValue =
            switch self {
            case .cancelled: "Action cancelled."
            case .unavailable(let action): "\(action.descriptor.title) is unavailable."
            case .recursion(let id): "Macro \(id.uuidString) calls itself."
            case .failed(let action, _): "\(action.descriptor.title) failed."
            case .key(let code): "Could not create a keyboard event for key \(code.formatted())."
            case .pointer: "The pointer position is unavailable."
            case .level(let target): "\(target.kind.title) is unavailable."
            case .pointerLock: "Could not lock the pointer."
            }
        return String(localized: message)
    }
}

@Observable final class Actions {
    @ObservationIgnored private weak var session: Session?
    private var runs: [UUID: (press: UUID, run: ActionRun)] = [:]
    @ObservationIgnored private var launches: [ActionValue.Kind: ActionRun] = [:]
    @ObservationIgnored private let output = InputOutputSession()
    @ObservationIgnored private var notices: [String: (text: String, expiry: Task<Void, Never>?)] = [:]
    @ObservationIgnored private var sleeps: [UUID: Task<Void, Never>] = [:]
    private let noticePress = UUID()
    let shell = Shell()
    private(set) var applicationNames: [String: String] = [:]
    nonisolated let menu: RadialMenuActions

    var selectedStep: UUID?
    var selectedSlot: UUID?
    var application: String?

    private var display: Display.ID { NSScreen.screens.screen(at: NSEvent.mouseLocation)?.displayID ?? .main }

    func level(_ target: ActionValue.Level) async throws(ActionError) -> Double? {
        try await menu.finishEditing()
        return try await target.read(on: display)?.value
    }

    init() { menu = RadialMenuActions() }

    func attach(in session: Session) { self.session = session }

    func observeApplications(in session: Session) async {
        let applications = Observations {
            Set(session.actionUses.compactMap { $0.action?[case: \.application]?.0?.rawValue }).union(session.store.macros.radialMenu.overrides.keys).union(
                [session.motion.application, session.actions.application].compactMap(\.self))
        }
        await applications.removeDuplicates().forEach { identifiers in
            let resolved = await Array(identifiers.async.compactMap { identifier in (try? await Installation.read(bundleIdentifier: identifier)).map { (identifier, $0.name) } })
            self.applicationNames = Dictionary(uniqueKeysWithValues: resolved)
        }
    }

    func detach() {
        interrupt()
        session = nil
        applicationNames = [:]
    }

    func interrupt() {
        exchange(&runs, with: [:]).values.forEach { $0.run.cancel() }
        exchange(&launches, with: [:]).values.forEach { $0.cancel() }
        exchange(&sleeps, with: [:]).values.forEach { $0.cancel() }
        exchange(&notices, with: [:]).values.forEach { $0.expiry?.cancel() }
        session?.indicators.dismiss(noticePress)
        menu.interrupt()
        output.releaseAll(in: session)
    }

    private func notify(_ notice: ActionValue.Notification, symbol: String) {
        let id = notice.id
        notices[id]?.expiry?.cancel()
        switch (notice.text, notice.duration) {
        case ("", _): notices[id] = nil
        case (let text, let duration?) where duration > .zero:
            notices[id] = (
                text,
                Task { [weak self] in
                    do {
                        try await Task.sleep(for: duration)
                        try Task.checkCancellation()
                        self?.notify(.init(id: id, text: ""), symbol: symbol)
                    } catch { return }
                }
            )
        case (let text, _): notices[id] = (text, nil)
        }
        let message = notices.keys.sorted().compactMap { notices[$0]?.text }.joined(separator: "\n")
        switch message {
        case "": session?.indicators.dismiss(noticePress)
        default: session?.indicators.present(.init(.label(message, symbol), press: noticePress))
        }
    }

    func preview() {
        launch(ActionValue.radialMenu.descriptor.kind) { [weak session, menu, application] () async throws(ActionError) in
            try await menu.receive(.init(), in: ActionError.require(session, or: .cancelled), application: application)
        }
    }

    func run(_ action: ActionValue) { launch(action.descriptor.kind) { [weak self] () async throws(ActionError) in try await ActionError.require(self, or: .cancelled).perform(action) } }

    private func launch(_ kind: ActionValue.Kind, _ work: @escaping @MainActor () async throws(ActionError) -> Void) {
        launches = launches.filter { $0.value.isRunning }
        let run = launches[kind] ?? ActionRun()
        launches[kind] = run
        run.start(.restartLatest) { _ async throws(ActionError) in
            try await work()
        } onFailure: { [weak self] error in
            self?.session?.report(error)
        }
    }

    func isRunning(_ id: UUID) -> Bool { runs[id]?.run.isRunning == true }

    func cancel(_ id: UUID) { runs.removeValue(forKey: id)?.run.cancel() }

    func perform(_ action: ActionValue, in context: ActionContext = .init()) async throws(ActionError) {
        let invocation = Invocation(session: try ActionError.require(session, or: .cancelled), action: action, context: context)
        let descriptor = action.descriptor
        do {
            switch context.edge {
            case .up, .cancel: try await descriptor.release(invocation)
            case .down, .change, .pulse:
                try ActionError.checkCancellation()
                try await descriptor.run(invocation)
            }
        } catch { throw ActionError(error, during: action) }
    }

    struct Invocation {
        let session: Session
        let action: ActionValue
        let context: ActionContext

        var owner: Actions { session.actions }

        func require<Value>(_ value: Value?) throws(ActionError) -> Value { try ActionError.require(value, or: .unavailable(action)) }

        var output: InputOutputSession { owner.output }

        func release() throws(ActionError) {
            let phase: CGScrollPhase =
                switch context.edge {
                case .cancel: .cancelled
                case .down, .up, .change, .pulse: .ended
                }
            try output.release(context.press, in: session, phase: phase)
        }

        func emit() throws(ActionError) { try ActionError.require(session.keyboard.emit(action.descriptor.mapping.output, for: context), .unavailable(action)) }

        func notify(_ notice: ActionValue.Notification) { owner.notify(notice, symbol: action.descriptor.symbol) }

        func sleep(after delay: Duration) {
            let request = UUID()
            owner.sleeps[request] = Task { [weak owner, action] in
                defer { owner?.sleeps[request] = nil }
                do {
                    try await Task.sleep(for: delay)
                    try Task.checkCancellation()
                    try SystemSleep.request()
                } catch is CancellationError { return } catch { owner?.session?.report(ActionError(error, during: action)) }
            }
        }

        func send(_ command: ActionValue.UserCommand) throws {
            let path = command.endpoint ?? "/Library/Application Support/org.pqrs/tmp/user/\(geteuid())/user_command_receiver.sock"
            try URL(filePath: path).localPath.sendDatagram(command.data)
        }

        func activate(_ history: ActionValue.RecentApplication) throws {
            let running = RunningApplication.listed.filter { !$0.isTerminated && $0.bundleURL?.pathExtension == "app" }
            let candidates = session.input.context.applications.compactMap { entry in
                running.first { app in entry.executable.map { $0 == app.executableURL?.path(percentEncoded: false) } ?? (entry.identifier != nil && entry.identifier == app.bundleIdentifier) }.map {
                    app in (entry, app)
                }
            }
            let start = min(max(history.index, 0), max(0, candidates.count - 1))
            let target = candidates.dropFirst(start).first { !history.excluding.matches([$0.0]) }
            try RunningApplication(require(target?.1)).activate()
        }

        func position(_ target: ActionValue.Position) async throws {
            func screen() throws -> CGRect {
                switch target.screen {
                case nil: return owner.display.bounds
                case let index?:
                    let screens = try Display.ids()
                    try ActionError.require(screens.indices.contains(index), .unavailable(action))
                    return screens[index].bounds
                }
            }
            let frame: CGRect
            switch target.relativeTo {
            case .screen: frame = try screen()
            case .focusedWindow:
                let desktop = await session.windows.snapshot
                let window = desktop.windows.first { $0.id == desktop.focusedWindowID }
                switch (window, target.fallback) {
                case (let window?, _): frame = window.frame
                case (nil, .screen): frame = try screen()
                case (nil, .stay): return
                }
            }
            try DesktopCursor.warp(to: CGPoint(x: frame.minX + target.x.offset(in: frame.width), y: frame.minY + target.y.offset(in: frame.height)))
        }

        func radialMenu() async throws(ActionError) { try await owner.menu.receive(context, in: session, application: session.motion.application) }

        func set(_ level: ActionValue.Level, to value: Double) async throws {
            try await owner.menu.finishEditing(level)
            try await level.source(on: owner.display).set(Float(ActionValue.Level.scale.fraction(of: value)))
        }

        func open(_ identifier: String, placement: WindowCommand.Placement? = nil) async throws {
            let limit = await session.windows.settings.policy.windowReadinessTimeout
            let installation = try require(await Installation.read(bundleIdentifier: identifier))
            _ = try await installation.open(within: limit, stateRestoration: .system)
            let place = placement.map { placement in { try await session.windows.execute(.place(placement), on: .application(bundleID: installation.identifier), waiting: limit) } }
            _ = try await place?()
        }

        func execute(_ command: WindowCommand, target: WindowTarget?) async throws {
            try await session.windows.execute(
                command, on: target ?? (context.target == .underPointer ? .underCursor(point: context.location) : .focused), modifiers: context.modifiers, hit: context.hit)
        }

        func finish(_ id: Tagged<MacroSettings, UUID>) throws(ActionError) {
            switch (context.edge, owner.runs[id.rawValue]?.press) {
            case (.cancel, let press?) where press == context.press: owner.cancel(id.rawValue)
            case (.cancel, _), (.up, _), (.down, _), (.change, _), (.pulse, _): try release()
            }
        }

        func play(_ id: Tagged<MacroSettings, UUID>) throws(ActionError) {
            let macros = session.store.macros.entries
            let macro = try require(macros[id: id.rawValue]?.known)
            owner.runs = owner.runs.filter { $0.value.run.isRunning }
            let run = owner.runs[macro.id]?.run ?? ActionRun()
            run.start(macro.retrigger) { [weak owner, session, context] _ async throws(ActionError) in
                let owner = try ActionError.require(owner, or: .cancelled)
                owner.runs[macro.id] = (context.press, run)
                try await macro.play(
                    target: context.target, flags: context.flags, reference: { $0[case: \.sequence]?.rawValue }, resolve: { macros[id: $0]?.known }, matches: session.input.router.matches,
                    failure: { problem -> ActionError in
                        switch problem {
                        case .cancelled: .cancelled
                        case .missing(let missing): .unavailable(.sequence(.init(rawValue: missing)))
                        case .recursion(let cycle): .recursion(cycle)
                        }
                    }
                ) { output, target async throws(ActionError) in
                    let pulse = ActionContext(target: target, location: context.location, hit: context.hit, flags: output.flags, hold: output.hold, device: context.device)
                    try await owner.perform(output.action, in: pulse)
                }
            } onFailure: { [weak owner] error in
                owner?.session?.report(error)
            }
        }
    }
}

nonisolated extension MappingAction.Coordinate {
    fileprivate func offset(in length: CGFloat) -> CGFloat {
        switch self {
        case .points(let value): CGFloat(value)
        case .percent(let percent): (length.rounded(.towardZero) * CGFloat(percent) / 100).rounded(.towardZero)
        }
    }
}
