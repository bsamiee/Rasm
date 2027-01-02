private import AsyncAlgorithms
private import Concurrency
internal import Files
internal import Foundation
internal import Hosting
private import InputMapping
private import Interface
private import Logging
internal import NowPlaying
internal import Observation
private import PrivacyUI
internal import ServiceLifecycle
private import Sparkle
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Session: Service {
    let store = DocumentModel<Preferences>()
    let settings = DocumentModel(.defaults("application"), initial: ApplicationPreferences())
    let navigation: Navigation
    let access = Access()
    let updates = SoftwareUpdate.Presentation()
    let integrations = Integrations()
    let devices = Devices()
    let keyboard = KeyboardRemapping()
    let motion = Motion()
    let input = InputSession()
    let actions = Actions()
    let usage: Usage
    let indicators = HUDController()
    let playback = PlaybackSession()
    let windows: WindowController
    var issue: LocalizedStringResource?
    private let requested = AsyncStream<URL>.makeStream()

    init() {
        navigation = Navigation(undoManager: store.undoManager)
        usage = Usage(settings: settings)
        windows = WindowController(directory: AppIdentity.current.state, requesting: [], inputFilters: [motion.filter], observeContacts: motion.observeContacts)
        updates.onFocus = { [navigation] in
            navigation.show(.settings)
            navigation.panels.detach()
        }
    }

    // --- [FAILURES]

    func report(_ error: any Error) {
        let failure = error as NSError
        let text = failure.localizedRecoverySuggestion.map { recovery -> LocalizedStringResource in "\(failure.localizedDescription) \(recovery)" } ?? "\(failure.localizedDescription)"
        let (level, shown): (Logger.Level, LocalizedStringResource?) = error.isCancellation ? (.debug, issue) : (.error, text)
        Logger.current.log(level: level, "Operation failed", error: error)
        issue = shown
    }

    func report(_ message: String) {
        Logger.current.error("\(message)")
        issue = "\(message)"
    }

    // --- [REQUESTS]

    func requestConfigurations(_ urls: [URL]) { urls.forEach { requested.continuation.yield($0) } }

    private func openRequestedConfigurations() async { await requested.stream.forEach { url in do { try await openConfiguration(url) } catch { report(error) } } }

    // --- [SETTINGS]

    private func applyWindowSettings() async {
        await Observations { [store] in store.windows }.removeDuplicates().forEach { settings in do { try await windows.update { settings.apply(to: &$0) } } catch { report(error) } }
    }

    private func applyUpdateChecks() async {
        await Observations { [store] in store.imported?.global.checksUpdates }.removeDuplicates().compactMap(\.self).forEach { updates.updater?.automaticallyChecksForUpdates = $0 }
    }

    // --- [LIFETIME]

    func run() async {
        actions.attach(in: self)
        await access.configure(in: self)
        let services: [@MainActor @Sendable (Session) async -> Void] = [
            navigation.run, access.run, devices.run, keyboard.run, motion.run, input.run, actions.observeApplications, usage.run, indicators.run, integrations.run,
            { session in await session.store.run { session.report($0) } }, { session in await session.settings.run { session.report($0) } },
            { session in await session.playback.run(refreshingOn: session.access.permissions.refreshes, invalidate: { session.access.permissions.refresh() }, onFailure: { session.report($0) }) },
            { session in do { try await session.windows.run() } catch { session.report(error) } }, { await $0.applyWindowSettings() }, { await $0.applyUpdateChecks() },
            { await $0.openRequestedConfigurations() }
        ]
        await cancelWhenGracefulShutdown { [self] in await services.concurrentForEach(maxConcurrent: services.count) { await $0(self) } }
        actions.detach()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum Application: Sendable {
    public static func main() -> Never {
        let session = Session()
        let configure: @MainActor @Sendable (SPUUpdater) -> Void =
            switch session.store.imported?.global.checksUpdates {
            case let checks?: { $0.automaticallyChecksForUpdates = checks }
            case nil: { _ in }
            }
        var app = AppLifecycle(scopes: [Session.self]) { [session] }
        app.loginItems = nil
        #if !DEBUG
            app.offersInstallation = true
        #endif
        app.registrationFailed = { session.report($0) }
        app.updates = SoftwareUpdate(configuration: .automatic, userDriver: { [updates = session.updates] _, _ in updates }, configure: configure)
        app.prepare = { [integrations = session.integrations] _ in integrations.register() }
        app.open = { session.requestConfigurations($0) }
        app.reopen = { [panels = session.navigation.panels] _, _ in
            panels.detach()
            return false
        }
        app.main()
    }
}
