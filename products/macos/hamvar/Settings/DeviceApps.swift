private import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
private import Encoding
private import Files
internal import Foundation
internal import Hosting
internal import Observation
private import Processes
internal import ServiceManagement
private import Subprocess
private import System
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class DeviceApps {
    nonisolated enum App: CaseIterable, Hashable, Sendable {
        case options
        case betterMouse
        case linearMouse
        case betterTouchTool
        case thePadToo
        case swish
        case karabiner

        var identity: (name: String, identifiers: [String]) {
            switch self {
            case .options: ("Logi Options+", ["com.logi.optionsplus", "com.logi.cp-dev-mgr"])
            case .betterMouse: ("BetterMouse", ["com.naotanhaocan.BetterMouse"])
            case .linearMouse: ("LinearMouse", ["com.lujjjh.LinearMouse"])
            case .betterTouchTool: ("BetterTouchTool", ["com.hegenberg.BetterTouchTool"])
            case .thePadToo: ("ThePadToo", ["com.naotanhaocan.thePadToo"])
            case .swish: ("Swish", ["co.highlyopinionated.swish"])
            case .karabiner: ("Karabiner-Elements", ["org.pqrs.Karabiner-Core-Service"])
            }
        }

        var symbol: String {
            switch self {
            case .karabiner: "keyboard"
            case .swish, .thePadToo: "rectangle.and.hand.point.up.left"
            default: "computermouse"
            }
        }

        private static let identifiers = Dictionary(uniqueKeysWithValues: allCases.flatMap { app in app.identity.identifiers.map { ($0, app) } })

        static func matching(_ identifier: String?) -> Self? { identifier.flatMap { identifiers[$0] } }

        private static let jobFolders: [URL] = {
            let local = FileManager.default.urls(for: .libraryDirectory, in: .localDomainMask)
            return (local + [URL.libraryDirectory]).map { $0.appending(component: "LaunchAgents") } + local.map { $0.appending(component: "LaunchDaemons") }
        }()

        fileprivate var hasBackgroundItem: Bool {
            identity.identifiers.contains { identifier in
                Self.jobFolders.contains { folder in
                    let file = folder.appending(component: identifier).appendingPathExtension(for: .propertyList)
                    return SMAppService.statusForLegacyPlist(at: file) == .enabled
                }
            }
        }
    }

    private nonisolated struct Jobs: Sendable {
        let enabled: Set<App>
        let running: [App: Set<ProcessInstance>]
        let keyboardBusy: Bool

        @concurrent static func read(listed: [RunningApplication], setup: Bool) async throws(ApplicationError) -> Self {
            let apps = setup ? App.allCases : [.karabiner]
            let copies = try await apps.flatMap(\.identity.identifiers).concurrentMap { identifier async throws(ApplicationError) in
                try await Installation.copies(ofBundleIdentifier: identifier).installations
            }
            return try ApplicationError.catching {
                let programs = copies.joined().compactMap { copy in App.matching(copy.identifier).map { (copy.executable, $0) } }
                let active = listed.compactMap { item in App.matching(item.bundleIdentifier).map { (item.executableURL, $0) } }
                let paths = try (programs + active).compactMap { url, app -> (FilePath, App)? in try url.flatMap { file in try FileError.ifPresent(file) { (try file.canonical().localPath, app) } } }
                let owners = Dictionary(paths, uniquingKeysWith: { first, _ in first })
                let core = owners.filter { $0.value == .karabiner }
                let seizing = try core.isEmpty ? [] : ProcessInstance.all(in: .user(0), executing: core.keys.contains)
                let agents = try setup && !owners.isEmpty ? ProcessInstance.all(in: .user(), executing: owners.keys.contains) : []
                let helpers = try Set(agents + seizing).subtracting(listed.map(\.process)).compactMap { process -> (App, ProcessInstance)? in
                    do { return try owners[process.executable()].map { ($0, process) } } catch where process.hasExited { return nil }
                }
                let enabled = setup ? Set(apps.filter(\.hasBackgroundItem)) : []
                return Self(enabled: enabled, running: Dictionary(grouping: helpers, by: \.0).mapValues { Set($0.map(\.1)) }, keyboardBusy: !seizing.isEmpty)
            }
        }
    }

    private var instances: [App: [RunningApplication]]?
    private var jobs: Jobs?
    private var observed: Set<App> = []
    var keyboardBusy: Bool { jobs?.keyboardBusy ?? true }
    var items: [App] { App.allCases.filter { observed.contains($0) || jobs?.enabled.contains($0) == true } }

    func running(_ app: App) -> Bool { instances?[app] != nil || jobs?.running[app] != nil }
    func stopped(_ app: App) -> Bool { observed.contains(app) && !running(app) }

    func run(in session: Session) async {
        let exits = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let changes = RunningApplication.listingChanges().map { false }
        let refreshes = merge(session.access.refreshes, exits.stream).map { true }
        await withDiscardingTaskGroup { group in
            await merge(changes, refreshes).forEach { refresh in
                let setup = session.access.needsSetup
                do throws(ApplicationError) {
                    let listed = try await RunningApplication.all { app in App.matching(app.bundleIdentifier).map { setup || $0 == .karabiner } == true }
                    let matches = listed.compactMap { instance in App.matching(instance.bundleIdentifier).map { ($0, instance) } }
                    let current = Dictionary(grouping: matches, by: \.0).mapValues { $0.map(\.1) }
                    switch instances {
                    case current where !refresh && jobs != nil: return
                    default: instances = current
                    }
                    observed.formUnion(current.keys)
                    let latest = try await Jobs.read(listed: listed, setup: setup)
                    try ApplicationError.checkCancellation()
                    let previous = exchange(&jobs, with: latest)
                    observed.formUnion(latest.running.keys)
                    observed.formUnion(previous?.enabled.subtracting(latest.enabled) ?? [])
                    let watching = Set((previous?.running ?? [:]).values.joined())
                    Set(latest.running.values.joined()).subtracting(watching).forEach { process in
                        group.addTask {
                            do {
                                _ = try await process.waitForExit()
                                exits.continuation.yield()
                            } catch where Task.isCancelled { return } catch { await session.report(error) }
                        }
                    }
                } catch .cancelled { return } catch { session.report(error) }
            }
            group.cancelAll()
        }
    }

    func quit(_ app: App, in session: Session) async {
        defer {
            LaunchdService.openSettings()
            session.access.refreshPermissions()
        }
        instances?[app]?.forEach { instance in do throws(ApplicationError) { try instance.requestTermination() } catch .notRunning, .cancelled { return } catch { session.report(error) } }
        await jobs?.running[app]?.concurrentForEach { process in do { try process.signal(.terminate) } catch where process.hasExited { return } catch { await session.report(error) } }
    }
}
