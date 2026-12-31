internal import AppKit
internal import AsyncAlgorithms
internal import Clocks
internal import Concurrency
internal import Desktop
internal import Encoding
internal import Interface
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class LockScreenPanels {
    private final class Owner: Sendable {
        let space: LockScreenSpace

        init(_ space: consuming LockScreenSpace) { self.space = space }
    }

    private let clock: AnyClock<Duration>
    private let sessionChanged: @MainActor () -> Void
    private let logger = Logger(subsystem: "WindowControl", category: "LockScreen")
    private let windows = NSHashTable<GlassVariantPanel>.weakObjects()
    private let transitions = AsyncLock()

    private var space: (level: Int32, owner: Owner)?
    private var generation: UInt64 = 0
    private var settling = DesktopPolicy.standard.spaceSwitchTimeout
    private var session: LoginSession?
    private var isSaverActive = false
    private var observation: Task<Void, Never>?
    private var showings: [ObjectIdentifier: UUID] = [:]
    private var bindings: [UUID: Task<Void, Never>] = [:]

    init(clock: any Clock<Duration>, sessionChanged: @escaping @MainActor () -> Void) { (self.clock, self.sessionChanged) = (AnyClock(clock), sessionChanged) }

    isolated deinit { retire() }

    var isActive: Bool { space != nil }
    var panels: [GlassVariantPanel] { windows.allObjects }

    private func report(_ work: () throws(WindowServerError) -> Void) { do throws(WindowServerError) { try work() } catch { logger.error("\(String(describing: error), privacy: .public)") } }

    // --- [OWNERSHIP]

    func adopt(_ requested: Int32?, settlingWithin timeout: Duration, committing commit: () throws(WindowServerError) -> Void) async throws(WindowServerError) {
        generation &+= 1
        let revision = generation
        try await transitions.withLock { () async throws(WindowServerError) in
            try WindowServerError.require(revision == generation, .cancelled)
            switch requested.flatMap({ level in LockScreenSpace.isAvailable ? level : nil }) {
            case let level? where level == space?.level: try commit()
            case let level?:
                let candidate = Owner(try await LockScreenSpace(level: level, settlingWithin: timeout, clock: clock))
                defer { extendLifetime(candidate) }
                let previous = space
                do throws(WindowServerError) {
                    try await join(candidate, revision: revision, timeout: timeout)
                    try candidate.space.setVisible(!isSaverActive)
                    cancelBindings()
                    space = (level, candidate)
                    try commit()
                } catch {
                    switch space?.owner {
                    case let active? where active === candidate:
                        cancelBindings()
                        space = previous
                    default: ()
                    }
                    let rollback: WindowServerError? = await withTaskCancellationShield {
                        switch space {
                        case let prior?:
                            return await WindowServerError.failure { () async throws(WindowServerError) in
                                try await join(prior.owner, revision: generation, timeout: settling)
                            }
                        case nil: return nil
                        }
                    }
                    throw error.adding([rollback])
                }
                observation = observation ?? observe()
            case nil:
                try commit()
                retire()
            }
            settling = timeout
        }
    }

    private func join(_ owner: Owner, revision: UInt64, timeout: Duration, after joined: Set<UUID> = []) async throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(revision == generation, .cancelled)
        let arriving = panels.lazy.compactMap { [showings] panel in
            showings[ObjectIdentifier(panel)].flatMap { showing in panel.isVisible && !joined.contains(showing) ? (panel, showing) : nil }
        }.first
        switch arriving {
        case nil: ()
        case let (panel, showing)?:
            let binding = try owner.space.submitBinding(panel)
            let failure = await WindowServerError.failure { () async throws(WindowServerError) in try await binding.settle(within: timeout, clock: clock) }
            switch showings[ObjectIdentifier(panel)] {
            case showing where panel.isVisible: try failure?.raise()
            default: ()
            }
            try await join(owner, revision: revision, timeout: timeout, after: joined.union([showing]))
        }
    }

    private func observe() -> Task<Void, Never> {
        Task { [weak self, logger] in
            async let savers: Void = LoginSession.screenSaverChanges().prefix { _ in !Task.isCancelled }.forEach { isActive in await self?.follow(saver: isActive) }
            do throws(DesktopError) { try await LoginSession.changes().forEach { reading in self?.follow(session: reading) } } catch {
                logger.error("Cannot observe the login session: \(String(describing: error), privacy: .public)")
            }
            await savers
        }
    }

    private func follow(saver isActive: Bool) {
        switch space {
        case let current? where !Task.isCancelled:
            isSaverActive = isActive
            report { () throws(WindowServerError) in try current.owner.space.setVisible(!isActive) }
        default: ()
        }
    }

    private func follow(session reading: Result<LoginSession, DesktopError>) {
        switch reading {
        case .success(let current) where !Task.isCancelled && current != session:
            session = current
            sessionChanged()
        case .success, .failure: ()
        }
    }

    func shutdown() async {
        let observer = observation
        retire()
        showings.removeAll()
        await observer?.value
        await withTaskCancellationShield {
            _ = try? await transitions.withLock {
                await bindings.values.async.forEach { task in await task.value }
            }
        }
    }

    private func retire() {
        generation &+= 1
        observation.take()?.cancel()
        cancelBindings()
        (space, session, isSaverActive) = (nil, nil, false)
    }

    private func cancelBindings() { bindings.values.forEach { binding in binding.cancel() } }

    // --- [PANELS]

    func destination(chosen id: Display.ID?, among displays: [Display]) -> Display? {
        session.flatMap { session in displays.display(chosen: id, during: session) } ?? id.flatMap { id in displays[id: id] }
    }

    func manage(_ window: GlassVariantPanel) { windows.add(window) }

    func bind(_ window: SurfacePanelWindow) {
        release(window)
        let showing = UUID()
        showings[ObjectIdentifier(window)] = showing
        report { () throws(WindowServerError) in
            let owner = space?.owner
            let binding = try owner?.space.submitBinding(window)
            bindings[showing] = binding.map { binding in
                Task { [weak self, clock, logger, settling] in
                    defer {
                        self?.bindings[showing] = nil
                        extendLifetime(owner)
                    }
                    let failure = await WindowServerError.failure { () async throws(WindowServerError) in try await binding.settle(within: settling, clock: clock) }
                    switch failure {
                    case let failure? where !Task.isCancelled: logger.error("A panel did not join the lock screen: \(String(describing: failure), privacy: .public)")
                    default: ()
                    }
                }
            }
        }
    }

    func release(_ window: SurfacePanelWindow?) {
        window.flatMap { window in showings.removeValue(forKey: ObjectIdentifier(window)) }.flatMap { showing in bindings[showing] }?.cancel()
    }
}
