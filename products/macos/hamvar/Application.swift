private import AsyncAlgorithms
private import Concurrency
private import Foundation
private import Hosting
private import Logging
internal import Observation
internal import ServiceLifecycle
internal import WindowControl

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum Application: Sendable {
    @MainActor public static func main() -> Never {
        let session = Session()
        var app = AppLifecycle(scopes: [Session.self]) {
            do { try session.store.load() } catch { session.report(error) }
            return [session]
        }
        app.loginItems = nil
        app.updates = session.updates.service
        app.prepare = { [companions = session.companions] _ in companions.register() }
        app.reopen = { [navigation = session.navigation] _, _ in
            navigation.open()
            return false
        }
        app.main()
    }
}

@MainActor @Observable final class Session: Service {
    let store = SettingsStore()
    let navigation: Navigation
    let access = Access()
    let updates: Updates
    let companions = Companions()
    let devices = Devices()
    let keyboard = KeyRoute()
    let motion = Motion()
    let input = InputSession()
    let actions = Actions()
    let usage = Usage()
    let indicators = Indicators()
    let playback = Player()
    let windows: WindowController
    var issue: String?

    init() {
        navigation = Navigation(undoManager: store.undoManager)
        updates = Updates(store: store)
        windows = WindowController(directory: AppIdentity.current.state, requesting: [], inputFilters: [motion.filter], observeContacts: motion.observeContacts)
    }

    func report(_ error: any Error) {
        switch error {
        case is CancellationError, WindowControlError.cancelled, SettingsStore.Failure.cancelled, ActionError.cancelled, HostingError.cancelled: break
        default:
            Logger.current.error("Operation failed", error: error)
            let failure = error as NSError
            issue = [failure.localizedDescription, failure.localizedRecoverySuggestion].compactMap(\.self).joined(separator: " ")
        }
    }

    func report(_ message: String) {
        Logger.current.error("\(message)")
        issue = message
    }

    // --- [LIFETIME]

    func run() async {
        actions.attach(in: self)
        updates.panelVisible = access.needsSetup
        let services: [@MainActor @Sendable (Session) async -> Void] = [
            navigation.run, store.run, usage.run, access.run, updates.run, devices.run, keyboard.run, input.run, motion.run, indicators.run, playback.run, companions.run,
            { await $0.applyWindowSettings() }, { session in do { try await session.windows.run() } catch { session.report(error) } }
        ]
        await cancelWhenGracefulShutdown { [self] in await services.concurrentForEach(maxConcurrent: services.count) { await $0(self) } }
        actions.detach()
        await usage.flush(in: self)
        do { try await store.flush() } catch { report(error) }
    }

    private func applyWindowSettings() async {
        let changes = Observations { [store] in store.preferences.windows }.removeDuplicates()
        await changes.forEach { settings in do { try await windows.update { settings.apply(to: &$0) } } catch { report(error) } }
    }
}
