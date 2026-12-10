import AppKit
import Applications
import AsyncAlgorithms
import CasePathsCore
import Diagnostics
import Logging
import Observation
import Overlays
import Processes
import ServiceLifecycle
import ServiceManagement
import Subprocess
import SwiftUI
import Telemetry
import Windowing

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum RelayApp {
    public static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    // --- [LIFECYCLE]

    private(set) var store: Result<AccountStore, ProcessError>?
    private let updater: SoftwareUpdate
    private let overlays = OverlayController()
    private let logger: Logger
    private let services: ServiceGroup
    @ObservationIgnored private var statusSession: StatusItemSession<RelayPanelRoot>?
    @ObservationIgnored private var launch: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var visibility: Task<Void, Never>?
    @ObservationIgnored private var glyphUpdates: Task<Void, Never>?

    override init() {
        let identity = AppIdentity.current
        let telemetry = Telemetry.bootstrap(
            scopes: [AppDelegate.self],
            configuration: Telemetry.Configuration(
                serviceName: identity.identifier,
                logsDirectory: identity.logs,
                serviceVersion: identity.version,
                preferences: identity.preferences,
                settings: identity.settings,
                registerAccepted: { key, values in identity.unrecognized.key(key, accepting: values) },
                reportUnrecognized: { variable, value, accepted in identity.unrecognized.add(variable: variable, value: value, accepted: accepted) },
                logUnrecognized: { logger in identity.unrecognized.log(to: logger) },
                preferencesFile: URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist"),
                syncPreferences: { previous in identity.syncPreferences(previous: previous) },
                defaultLogRetention: .seconds(45 * 86_400),
            ),
        )
        logger = Logger(label: String(reflecting: AppDelegate.self))
        updater = SoftwareUpdate()
        services = ServiceGroup(services: [telemetry, MetricKitReports(to: logger)], logger: logger)
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        NSApplication.shared.unhideWithoutActivation()
        EditMenu.install()
        logCrashReports()
        installStatusItem()

        if SMAppService.mainApp.status == .notRegistered {
            switch Result(catching: SMAppService.mainApp.register) {
                case .success: logger.notice("registered login item")
                case .failure(let error): logger.error("login item register failed", error: error)
            }
        }
        running = Task(name: "Telemetry") { [services, logger] in
            do { try await services.run() } catch { logger.error("telemetry services failed", error: error) }
        }
        launch = Task(name: "Launch Relay") { [self] in
            switch await Result(catching: { () async throws(ProcessError) in try await Subprocess.Environment.loginShell(within: .seconds(5)) }).map(AccountStore.init(environment:)) {
                case .failure(let failure) where failure.reason.is(\.cancelled): logger.info("quit canceled launch during login shell read")
                case .failure(let failure):
                    store = .failure(failure)
                    logger.error("login shell environment read failed", error: failure)
                case .success(let started):
                    store = .success(started)
                    started.start()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task(name: "Quit Relay") { [self] in
            visibility?.cancel()
            glyphUpdates?.cancel()
            launch?.cancel()
            await visibility?.value
            await glyphUpdates?.value
            await launch?.value
            statusSession?.tearDownSession()
            overlays.invalidate()
            if case .success(let launched) = store { await launched.stop() }
            await services.triggerGracefulShutdown()
            await running?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // --- [STATUS_ITEM]

    private static let glyphRenderer = StatusItemGlyphRenderer()

    private var requiresAttention: Bool {
        switch store {
            case .failure:
                true
            case .success(let accountStore):
                accountStore.antigravityNotice != nil
                    || accountStore.authentication?.phase.is(\.refused) == true
                    || accountStore.accounts.contains { model in model.signIn != nil }
            case .none:
                false
        }
    }

    private func installStatusItem() {
        let session = StatusItemSession(autosaveName: AppIdentity.current.identifier, archetype: .popover) {
            RelayPanelRoot(delegate: self, overlays: overlays) { [weak self] size in
                self?.resizePanel(to: size)
            }
        }
        session.contextMenu = HostedMenu.makeMenu {
            RelayContextMenu(delegate: self)
        }
        if let sleepGate = session.panel?.sleepGate {
            sleepGate.setOccluded(true)
            overlays.observeSleepGate(sleepGate)
        }
        session.install(glyph: Self.statusGlyphImage(showsStatusDot: false), accessibilityTitle: "Relay")
        statusSession = session

        visibility = Task(name: "Relay Panel Visibility") { [self, session] in
            for await (presented, currentStore) in Observations({ (session.isPresented, self.store?[case: \.success]) })
                .removeDuplicates(by: { lhs, rhs in lhs.0 == rhs.0 && lhs.1 === rhs.1 })
            {
                guard !Task.isCancelled else { return }
                currentStore?.setMenuBarExtraVisible(presented)
                if !presented {
                    session.panel?.sleepGate.setOccluded(true)
                }
            }
        }

        glyphUpdates = Task(name: "Relay Status Glyph") { [self, session] in
            for await attention in Observations({ self.requiresAttention }).removeDuplicates() {
                guard !Task.isCancelled else { return }
                session.updateGlyph(Self.statusGlyphImage(showsStatusDot: attention))
            }
        }
    }

    private func resizePanel(to size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
            let session = statusSession,
            session.isPresented,
            let panel = session.panel,
            let current = panel.panelWindow?.frame,
            abs(current.width - size.width) > 0.5 || abs(current.height - size.height) > 0.5
        else { return }
        if let (_, _, bounds) = PanelPlacementResolver.visibleStatusButton(session.statusItem?.button) {
            panel.updateFrame(at: .anchored(rect: bounds, edge: .bottom, flipIfOverflow: false), size: size)
        }
    }

    static func statusGlyphImage(showsStatusDot: Bool) -> NSImage {
        let size = StatusItemGlyphSpec.defaultPointSize
        let base = NSImage(resource: .mark)
        let dotImage = showsStatusDot ? glyphRenderer.image(for: StatusItemGlyphSpec(pointSize: size, hasStatusDot: true)) : nil
        let image = NSImage(size: size, flipped: false) { bounds in
            let markRect = StatusItemPixelGrid.snapRect(CGRect(x: (bounds.width - 16) * 0.5, y: (bounds.height - 16) * 0.5, width: 16, height: 16))
            base.draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1)
            if let dotImage {
                let halo = StatusItemPixelGrid.snapRect(CGRect(x: bounds.maxX - 7, y: bounds.minY, width: 7, height: 7))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: halo).fill()
                NSGraphicsContext.restoreGraphicsState()
                dotImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // --- [DIAGNOSTICS]

    private func logCrashReports() {
        let defaults = UserDefaults.standard
        let scan = CrashReportMonitor().scan(since: defaults.object(forKey: CrashReportMonitor.sinceKey) as? Date)
        defaults.set(scan.scannedAt, forKey: CrashReportMonitor.sinceKey)
        for failure in scan.failures {
            logger.warning("crash report read failed", error: failure)
        }
        for entry in scan.reports {
            switch entry.json {
                case .success(let json):
                    logger.critical(
                        "previous crash report",
                        metadata: [
                            "file": "\(entry.report.url.lastPathComponent, privacy: .public)",
                            "report": "\(json, privacy: .private)",
                        ],
                    )
                case .failure(let error):
                    logger.warning("crash report encode failed", error: error)
            }
        }
    }
}

private struct RelayPanelRoot: View {
    let delegate: AppDelegate
    let overlays: OverlayController
    let onResize: (CGSize) -> Void

    var body: some View {
        MenuBarExtraContent(store: delegate.store, overlays: overlays)
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { size in
                onResize(size)
            }
    }
}

private struct RelayContextMenu: View {
    let delegate: AppDelegate

    var body: some View {
        RelayMenuItems(store: delegate.store?[case: \.success])
    }
}
