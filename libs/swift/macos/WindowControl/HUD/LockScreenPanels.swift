internal import AppKit
internal import Clocks
internal import Concurrency
internal import CoreGraphics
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
    private var space: (level: Int32, owner: Owner)?
    private var session: LoginSession?
    private var isSaverActive = false
    private var observation: Task<Void, Never>?
    private var bindings: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(clock: any Clock<Duration>, sessionChanged: @escaping @MainActor () -> Void) { (self.clock, self.sessionChanged) = (AnyClock(clock), sessionChanged) }

    isolated deinit { retire() }

    var isActive: Bool { space != nil }

    var panels: [GlassVariantPanel] { windows.allObjects }

    private var visibleIDs: [CGWindowID] { panels.filter(\.isVisible).compactMap { window in CGWindowID(exactly: window.windowNumber) } }

    func destination(chosen id: Display.ID?, among displays: [Display]) -> Display? {
        isActive ? session.flatMap { session in displays.display(chosen: id, during: session) } ?? id.flatMap { id in displays[id: id] } : id.flatMap { id in displays[id: id] }
    }

    // --- [OWNERSHIP]

    func adopt(_ requested: Int32?) async throws(WindowServerError) {
        switch (LockScreenSpace.isAvailable, requested) {
        case (true, let level?) where level == space?.level: return
        case (true, let level?):
            let candidate = Owner(try await LockScreenSpace(level: level, clock: clock))
            do throws(WindowServerError) {
                try await join(candidate)
                try candidate.space.setVisible(!isSaverActive)
            } catch {
                let rollback = await withTaskCancellationShield {
                    await WindowServerError.failure { () async throws(WindowServerError) in try await space?.owner.space.submitBinding(visibleIDs).settle(clock: clock) }
                }
                throw error.adding([rollback])
            }
            space = (level, candidate)
            observation = observation ?? observe()
        case (false, _), (true, nil): retire()
        }
    }

    private func join(_ owner: Owner, after joined: Set<CGWindowID> = []) async throws(WindowServerError) {
        let arriving = Set(visibleIDs).subtracting(joined)
        try await owner.space.submitBinding(arriving.sorted()).settle(clock: clock)
        let next = arriving.isEmpty ? nil : join
        try await next?(owner, joined.union(arriving))
    }

    func retire() {
        observation.take()?.cancel()
        exchange(&bindings, with: [:]).values.forEach { binding in binding.cancel() }
        (space, session) = (nil, nil)
    }

    private func observe() -> Task<Void, Never> {
        Task { [weak self, logger] in
            async let savers: Void = LoginSession.screenSaverChanges().forEach { isActive in await self?.follow(saver: isActive) }
            do throws(DesktopError) { try await LoginSession.changes().forEach { reading in self?.follow(session: reading) } } catch {
                logger.error("Cannot observe the login session: \(String(describing: error), privacy: .public)")
            }
            await savers
        }
    }

    private func follow(saver isActive: Bool) {
        isSaverActive = isActive
        report { () throws(WindowServerError) in try space?.owner.space.setVisible(!isActive) }
    }

    private func follow(session reading: Result<LoginSession, DesktopError>) {
        switch reading {
        case .success(let current) where current != session:
            session = current
            sessionChanged()
        case .success, .failure: ()
        }
    }

    private func report(_ work: () throws(WindowServerError) -> Void) {
        do throws(WindowServerError) { try work() } catch { logger.error("\(String(describing: error), privacy: .public)") }
    }

    // --- [PANELS]

    func manage(_ window: GlassVariantPanel) { windows.add(window) }

    func bind(_ window: SurfacePanelWindow) {
        release(window)
        report { () throws(WindowServerError) in
            let owner = space?.owner
            let binding = try owner?.space.submitBinding(window)
            bindings[ObjectIdentifier(window)] = binding.map { binding in
                Task { [clock, logger] in
                    defer { extendLifetime(owner) }
                    do throws(WindowServerError) { try await binding.settle(clock: clock) } catch where Task.isCancelled { return } catch {
                        logger.error("A panel did not join the lock screen: \(String(describing: error), privacy: .public)")
                    }
                }
            }
        }
    }

    func release(_ window: SurfacePanelWindow?) { window.flatMap { window in bindings.removeValue(forKey: ObjectIdentifier(window)) }?.cancel() }
}
