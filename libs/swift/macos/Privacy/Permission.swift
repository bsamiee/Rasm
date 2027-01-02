internal import AVFoundation
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreBluetooth
internal import CoreFoundation
internal import CoreGraphics
internal import Dispatch
internal import Encoding
internal import ExecutionPolicy
public import Foundation
internal import IOKit.hidsystem
internal import MemberwiseInit
internal import Network
internal import Processes
internal import ServiceManagement
internal import Synchronization
internal import UniformTypeIdentifiers
public import UserNotifications
internal import dnssd

// --- [TYPES] ---------------------------------------------------------------------------

package struct LocalizedResourceFormat: FormatStyle {
    private var locale = Locale.current

    package init() {}

    package func locale(_ locale: Locale) -> Self {
        var format = self
        format.locale = locale
        return format
    }

    package func format(_ value: LocalizedStringResource) -> String {
        var resource = value
        resource.locale = locale
        return String(localized: resource)
    }
}

extension FormatStyle where Self == LocalizedResourceFormat { package static var localized: Self { Self() } }

public struct Permission: CustomStringConvertible, Identifiable, Sendable {
    public enum ID: Hashable, Codable, Sendable {
        case accessibility(Set<String>)
        case appleEvents(String?)
        case bluetooth
        case camera
        case developerTool
        case launchdJob(String)
        case listenEvent
        case eventTap
        case localNetwork(String?)
        case microphone
        case notifications(UInt)
        case pasteboard
        case postEvent
        case screenCapture
        case timeSensitiveNotifications
        case other(String)
    }

    public enum Status: Hashable, Sendable {
        case granted
        case limited
        case indeterminate
        case denied
        case notDetermined
        case awaitingApproval
        case restricted
        case unavailable

        public var allowsUse: Bool { self == .granted || self == .limited }
        public var canAdvanceSetup: Bool { self == .granted || self == .indeterminate }
    }

    public enum Reading: Sendable {
        case immediate(@Sendable () -> Status)
        case awaited(@Sendable () async -> Status)
    }

    public struct SettingsPage: Sendable {
        package static let systemSettings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences")

        public let title: LocalizedStringResource
        public let path: LocalizedStringResource
        public let url: URL?
        package let open: (@MainActor @Sendable () -> Void)?

        public init(_ title: LocalizedStringResource, path: LocalizedStringResource, url: URL?, open: (@MainActor @Sendable () -> Void)? = nil) {
            (self.title, self.path, self.url, self.open) = (title, path, url, open)
        }

        private enum Pane: String {
            case privacy = "com.apple.settings.PrivacySecurity.extension"
            case notifications = "com.apple.Notifications-Settings.extension"
            case loginItems = "com.apple.LoginItems-Settings.extension"
        }

        private init(_ title: LocalizedStringResource, path: LocalizedStringResource, pane: Pane, query: URLQueryItem? = nil, open: (@MainActor @Sendable () -> Void)? = nil) {
            var components = URLComponents()
            (components.scheme, components.path, components.queryItems) = ("x-apple.systempreferences", pane.rawValue, query.map { query in [query] })
            let destination = components.url ?? Self.systemSettings
            self.init(title, path: path, url: destination, open: open)
        }

        public static func privacy(_ title: LocalizedStringResource, anchor: String) -> Self {
            Self(title, path: .init("System Settings › Privacy & Security › \(title, format: .localized)", bundle: .module), pane: .privacy, query: URLQueryItem(name: anchor, value: nil))
        }

        public static func notifications(for bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Self {
            let name =
                bundleIdentifier == Bundle.main.bundleIdentifier
                ? NSRunningApplication.current.localizedName
                : bundleIdentifier.flatMap { identifier in
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { url in FileManager.default.displayName(atPath: url.path(percentEncoded: false)) }
                }
            return Self(
                .init("Notifications", bundle: .module),
                path: name.map { name in .init("System Settings › Notifications › \(name)", bundle: .module) } ?? .init("System Settings › Notifications", bundle: .module), pane: .notifications,
                query: bundleIdentifier.map { identifier in URLQueryItem(name: "id", value: identifier) })
        }

        public static let loginItems = Self(
            .init("Login Items & Extensions", bundle: .module), path: .init("System Settings › General › Login Items & Extensions", bundle: .module), pane: .loginItems,
            open: { SMAppService.openSystemSettingsLoginItems() })
    }

    private final class BluetoothRequest: NSObject, CBCentralManagerDelegate, Sendable {
        private let states = AsyncStream<CBManagerState>.makeStream(bufferingPolicy: .bufferingNewest(1))

        func run() async {
            let manager = CBCentralManager(delegate: self, queue: Permission.promptQueue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            defer {
                manager.delegate = nil
                states.continuation.finish()
                extendLifetime(self)
            }
            _ = await states.stream.first { state in state == .unsupported || CBManager.authorization != .notDetermined }
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) { states.continuation.yield(central.state) }
    }

    private struct Declarations: Sendable {
        static let current = Self(bundle: .main)

        let purposes: Set<String>
        let services: [String: Browse]
        let isNotificationHost: Bool

        init(bundle: Bundle) {
            let keys = (bundle.infoDictionary ?? [:]).keys
            purposes = Set(keys.filter { key in (bundle.object(forInfoDictionaryKey: key) as? String)?.contains(where: { !$0.isWhitespace }) == true })
            let names = Set((bundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []).filter { service in service.contains { !$0.isWhitespace } })
            services = Dictionary(uniqueKeysWithValues: names.map { name in (name, Browse(name)) })
            let type = try? bundle.bundleURL.resourceValues(forKeys: [.contentTypeKey]).contentType
            isNotificationHost = bundle.bundleIdentifier?.isEmpty == false && (type == .applicationBundle || type == .applicationExtension)
        }
    }

    public let id: ID
    public let title: LocalizedStringResource
    public let settings: SettingsPage
    public let requiresAdministrator: Bool
    private let changes: (@Sendable () -> AsyncStream<Void>)?
    private let refresh: (@Sendable () -> Void)?
    private let reading: Reading
    private let ask: (@Sendable () async throws(PrivacyError) -> Void)?

    public init(
        _ id: ID, title: LocalizedStringResource? = nil, settings: SettingsPage, usageDescription: String? = nil, requiresAdministrator: Bool = false,
        changes: (@Sendable () -> AsyncStream<Void>)? = nil, refresh: (@Sendable () -> Void)? = nil, reading: Reading, request: (@Sendable () async throws(PrivacyError) -> Void)? = nil
    ) {
        let isDeclared = usageDescription.map(Declarations.current.purposes.contains) != false
        (self.id, self.title, self.settings) = (id, title ?? settings.title, settings)
        self.requiresAdministrator = requiresAdministrator
        (self.reading, ask, self.changes, self.refresh) = isDeclared ? (reading, request, changes, refresh) : (.immediate { .unavailable }, nil, nil, nil)
    }

    public var description: String { String(localized: title) }
    public var isRequestable: Bool { ask != nil }
}

extension Permission: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension Permission.Status {
    public init<Access: Hashable>(_ access: Access, as statuses: [Access: Self]) { self = statuses[access] ?? .unavailable }

    public init(granted: Bool) { self = granted ? .granted : .notDetermined }

    init(networkRefusal error: NWError) { self = error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) ? .denied : .indeterminate }
}

extension Permission {
    private static func responsibleName() -> String? {
        do {
            let current = try ProcessInstance.current()
            let owner = try current.responsible()
            return owner == current ? nil : try owner.name()
        } catch { return nil }
    }

    private static let prompting = AsyncLock()
    private static let promptQueue = DispatchSerialQueue(label: "\(String(reflecting: Permission.self)).prompts")
    private static let readingQueue = DispatchSerialQueue(label: "\(String(reflecting: Permission.self)).readings")

    // --- [CONTROL]

    private static let requests = SharedTasks<ID, PrivacyError?, Never>()
    private static let controlSettings = {
        let title: LocalizedStringResource = if #available(macOS 27.3, *) { .init("System & App Protection Override", bundle: .module) } else { .init("Accessibility", bundle: .module) }
        return SettingsPage.privacy(title, anchor: "Privacy_Accessibility")
    }()

    public static let accessibility = accessibility(of: [])

    public static func accessibility(of bundleIdentifiers: some Sequence<String>) -> Self {
        let applications = Set(bundleIdentifiers)
        let id = ID.accessibility(applications)
        let isReadable = if #available(macOS 27.3, *) { true } else { applications.isEmpty }
        return Self(
            id, settings: controlSettings, reading: .immediate { isReadable ? Status(granted: isTrusted(for: applications)) : .unavailable },
            request: { _ = isTrusted(for: applications, prompting: true) })
    }

    static func isTrusted(for applications: Set<String>, prompting: Bool = false, check: (CFDictionary?) -> Bool = AXIsProcessTrustedWithOptions) -> Bool {
        var options: [CFString: Any] = unsafe [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): prompting]
        if #available(macOS 27.3, *) { options[kAXTrustedCheckOptionTargetBundleIdentifier] = applications.isEmpty ? [kAXTrustedCheckTargetAllApplications as String] : applications.sorted() }
        return check(options as CFDictionary)
    }

    public static let postEvent = Self(.postEvent, settings: controlSettings, reading: .immediate { Status(granted: CGPreflightPostEventAccess()) }, request: { _ = CGRequestPostEventAccess() })

    // --- [INPUT]

    public static let listenEvent = Self(
        .listenEvent, settings: .privacy(.init("Input Monitoring", bundle: .module), anchor: "Privacy_ListenEvent"),
        reading: .immediate {
            Status(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent), as: [kIOHIDAccessTypeGranted: .granted, kIOHIDAccessTypeDenied: .denied, kIOHIDAccessTypeUnknown: .notDetermined])
        }, request: { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) })

    public static let eventTap = Self(
        .eventTap, title: .init("Listen for input events", bundle: .module), settings: listenEvent.settings, reading: .immediate { Status(granted: CGPreflightListenEventAccess()) },
        request: { _ = CGRequestListenEventAccess() })

    public static let bluetooth = Self(
        .bluetooth, settings: .privacy(.init("Bluetooth", bundle: .module), anchor: "Privacy_Bluetooth"), usageDescription: "NSBluetoothAlwaysUsageDescription",
        reading: .immediate { Status(CBManager.authorization, as: [.allowedAlways: .granted, .denied: .denied, .restricted: .restricted, .notDetermined: .notDetermined]) },
        request: { await BluetoothRequest().run() })

    // --- [LOCAL_NETWORK]

    private final class Browse: Sendable {
        let service: String
        private let changes = Broadcast<Void>()
        private let starts = Broadcast<Signal>()
        private enum Signal { case request, refresh }
        private let sessions = SharedTasks<String, Void, Never>()
        private let reading = Mutex(Status.notDetermined)

        init(_ service: String) { self.service = service }

        var status: Status { reading.withLock(\.self) }
        private static let requested = "localNetwork.requested"
        private static let choices = Mutex(())

        private var requests: Set<String> { Set(UserDefaults.standard.stringArray(forKey: Self.requested) ?? []) }

        func request() {
            Self.choices.withLock { _ in UserDefaults.standard.set(Array(requests.union([service])), forKey: Self.requested) }
            publish(.indeterminate)
            starts.yield(.request)
        }

        func refresh() { starts.yield(.refresh) }

        private func publish(_ status: Status) {
            reading.withLock { $0 = status }
            changes.yield(())
        }

        func updates() -> AsyncStream<Void> {
            AsyncStream(bufferingPolicy: .bufferingNewest(1)) { signal in
                let events = changes.stream(bufferingPolicy: .bufferingNewest(1))
                let requests = starts.stream(initial: self.requests.contains(self.service) ? [.request] : [], bufferingPolicy: .bufferingNewest(1))
                let task = Task { [self] in
                    let pending = requests.filter { [self] event in event == .request || (self.requests.contains(service) && status != .granted) }
                    async let _: Void = pending.forEachLatest { _ in _ = await self.sessions.outcome(for: self.service) { await self.browse() } }
                    await events.forEach { _ in signal.yield() }
                }
                signal.onTermination = { _ in task.cancel() }
            }
        }

        private func browse() async {
            let browser = NetworkBrowser(for: .bonjour(service)).onStateUpdate { [self] _, state in
                let next: Status =
                    switch state {
                    case .ready: .indeterminate
                    case .waiting(let error), .failed(let error): Status(networkRefusal: error)
                    case .setup, .cancelled: status
                    @unknown default: .indeterminate
                    }
                publish(next)
            }
            do { try await browser.run { [self] endpoints in publish(endpoints.isEmpty ? .indeterminate : .granted) } } catch where Task.isCancelled { return } catch {
                publish((error as? NWError).map(Status.init(networkRefusal:)) ?? .indeterminate)
            }
        }
    }

    public static func localNetwork(browsing service: String? = nil) -> Self {
        let services = Declarations.current.services
        let name = service ?? (services.count == 1 ? services.keys.first : nil)
        let browse = name.flatMap { name in services[name] }
        let request: (@Sendable () async throws(PrivacyError) -> Void)? = browse.map { browse in { @Sendable in browse.request() } }
        return Self(
            .localNetwork(name), settings: .privacy(.init("Local Network", bundle: .module), anchor: "Privacy_LocalNetwork"), usageDescription: "NSLocalNetworkUsageDescription",
            changes: browse.map { browse in { @Sendable in browse.updates() } }, refresh: browse.map { browse in { @Sendable in browse.refresh() } },
            reading: .immediate { browse?.status ?? .unavailable }, request: request)
    }

    // --- [NOTIFICATIONS]

    @MemberwiseInit(.package) package struct Delivery: Sendable {
        package let authorization: UNAuthorizationStatus
        package let alert: UNNotificationSetting
        package let sound: UNNotificationSetting
        package let badge: UNNotificationSetting
        package let center: UNNotificationSetting
        @Init(default: UNNotificationSetting.notSupported) package let lockScreen: UNNotificationSetting
        @Init(default: UNNotificationSetting.notSupported) package let priority: UNNotificationSetting
        @Init(default: UNNotificationSetting.notSupported) package let critical: UNNotificationSetting
        @Init(default: false) package let providesSettings: Bool

        package var canDeliver: Bool { [UNAuthorizationStatus.authorized, .provisional].contains(authorization) && [alert, center, lockScreen, sound, badge, critical].contains(.enabled) }

        func status(for options: UNAuthorizationOptions) -> Status {
            let required: [(UNAuthorizationOptions, UNNotificationSetting)] = [(.alert, alert), (.badge, badge), (.sound, sound), (.criticalAlert, critical)]
            let routesSettings = !options.contains(.providesAppNotificationSettings) || providesSettings
            return switch authorization {
            case .authorized: routesSettings && required.allSatisfy { option, setting in !options.contains(option) || setting == .enabled } ? .granted : .limited
            case .provisional: routesSettings && options.contains(.provisional) && (!options.contains(.criticalAlert) || critical == .enabled) ? .granted : .limited
            case .denied: .denied
            case .notDetermined: .notDetermined
            @unknown default: .unavailable
            }
        }
    }

    private static let deliveries = SharedTasks<URL, Delivery?, Never>()

    package static func delivery() async -> Delivery? {
        await deliveries.outcome(for: Bundle.main.bundleURL) {
            await notificationSettings { settings in
                Delivery(
                    authorization: settings.authorizationStatus, alert: settings.alertSetting, sound: settings.soundSetting, badge: settings.badgeSetting, center: settings.notificationCenterSetting,
                    lockScreen: settings.lockScreenSetting, priority: settings.timeSensitiveSetting, critical: settings.criticalAlertSetting, providesSettings: settings.providesAppNotificationSettings
                )
            }
        }?.success ?? nil
    }

    public static let timeSensitiveNotifications = Self(
        .timeSensitiveNotifications, title: .init("Time Sensitive Notifications", bundle: .module), settings: .notifications(),
        reading: .awaited { await delivery().map { settings in Status(settings.priority, as: [.enabled: .granted, .disabled: .denied]) } ?? .unavailable })

    public static func notifications(_ options: UNAuthorizationOptions = [.alert, .sound]) -> Self {
        Self(
            .notifications(options.rawValue), settings: .notifications(), reading: .awaited { await delivery()?.status(for: options) ?? .unavailable },
            request: { () async throws(PrivacyError) in do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options: options) } catch { throw .request(error as NSError) } })
    }

    @concurrent public static func notificationSettings<Value: Sendable>(_ read: @Sendable (UNNotificationSettings) -> Value) async -> Value? {
        let settings = !Task.isCancelled && Declarations.current.isNotificationHost ? await UNUserNotificationCenter.current().notificationSettings() : nil
        return Task.isCancelled ? nil : settings.map(read)
    }

    // --- [CAPTURE]

    public static let screenCapture = Self(
        .screenCapture, settings: .privacy(.init("Screen & System Audio Recording", bundle: .module), anchor: "Privacy_ScreenCapture"),
        reading: .immediate { Status(granted: CGPreflightScreenCaptureAccess()) }, request: { _ = CGRequestScreenCaptureAccess() })

    public static let camera = capture(.camera, .video, .init("Camera", bundle: .module), anchor: "Privacy_Camera", usageDescription: "NSCameraUsageDescription")
    public static let microphone = capture(.microphone, .audio, .init("Microphone", bundle: .module), anchor: "Privacy_Microphone", usageDescription: "NSMicrophoneUsageDescription")

    private static func capture(_ id: ID, _ media: AVMediaType, _ title: LocalizedStringResource, anchor: String, usageDescription: String) -> Self {
        Self(
            id, settings: .privacy(title, anchor: anchor), usageDescription: usageDescription,
            reading: .immediate { Status(AVCaptureDevice.authorizationStatus(for: media), as: [.authorized: .granted, .denied: .denied, .restricted: .restricted, .notDetermined: .notDetermined]) },
            request: { _ = await AVCaptureDevice.requestAccess(for: media) })
    }

    // --- [APPLICATIONS]

    public static let appleEvents = appleEvents(to: nil, reading: .immediate { .unavailable })

    public static func appleEvents(to application: String?, reading: Reading, request: (@Sendable () async throws(PrivacyError) -> Void)? = nil) -> Self {
        Self(
            .appleEvents(application), settings: .privacy(.init("Automation", bundle: .module), anchor: "Privacy_Automation"), usageDescription: "NSAppleEventsUsageDescription", reading: reading,
            request: request)
    }

    public static let pasteboard = Self(
        .pasteboard, settings: .privacy(.init("Paste from Other Apps", bundle: .module), anchor: "Privacy_Pasteboard"),
        reading: .immediate { Status(NSPasteboard.general.accessBehavior, as: [.alwaysAllow: .granted, .alwaysDeny: .denied, .default: .notDetermined, .ask: .notDetermined]) })

    public static let developerTool = Self(
        .developerTool, settings: .privacy(.init("Developer Tools", bundle: .module), anchor: "Privacy_DevTools"),
        reading: .immediate { Status(EPDeveloperTool().authorizationStatus, as: [.authorized: .granted, .denied: .denied, .restricted: .restricted, .notDetermined: .notDetermined]) },
        request: {
            let tool = EPDeveloperTool()
            _ = await tool.requestAccess()
            extendLifetime(tool)
        })

    // --- [STATUS]

    package var missing: PrivacyError? { preflight.flatMap(missing(when:)) }

    package var preflight: Status? {
        switch reading {
        case .immediate(let read): read()
        case .awaited: nil
        }
    }

    @concurrent public func currentStatus() async -> Status {
        switch reading {
        case .immediate(let read): await withTaskExecutorPreference(Self.readingQueue) { read() }
        case .awaited(let read): await read()
        }
    }

    public func statuses<Events: AsyncSequence<Void, Never> & Sendable>(refreshingOn events: Events = AsyncStream<Void> { _ in }) -> some AsyncSequence<Status, Never> & Sendable {
        readings(after: chain(CollectionOfOne(()).async, events)).removeDuplicates()
    }

    package func readings(after events: some AsyncSequence<Void, Never> & Sendable) -> some AsyncSequence<Status, Never> & Sendable {
        let invalidations = events.map { _ in self.refresh }
        let updates = (changes?() ?? AsyncStream { _ in }).map { _ -> (@Sendable () -> Void)? in nil }
        return merge(invalidations, updates).prefix { _ in !Task.isCancelled }.map { restart in
            restart?()
            return await currentStatus()
        }
    }

    public func missing(when status: Status) -> PrivacyError? { missing(when: status, to: Self.responsibleName()) }

    func missing(when status: Status, to name: @autoclosure () -> String?) -> PrivacyError? {
        switch status {
        case .granted: nil
        case .denied: .denied(self, to: name())
        case .notDetermined, .awaitingApproval, .indeterminate, .limited: .notDetermined(self, to: name())
        case .restricted: .restricted(self)
        case .unavailable: .unavailable(self)
        }
    }

    // --- [REQUESTS]

    @concurrent @discardableResult public static func request(_ permissions: [Self]) async -> [PrivacyError] { await request(permissions, responsibleName: responsibleName) }

    static func request(_ permissions: [Self], responsibleName: () -> String?) async -> [PrivacyError] {
        let ordered = permissions.uniqued(on: \.id)
        var failures: [Self: PrivacyError] = [:]
        let requested = ordered.filter(\.isRequestable)
        await requested.async.prefix { _ in !Task.isCancelled }.forEach { permission in
            let outcome = await requests.outcome(for: permission.id) {
                do { return try await prompting.withLock { await withTaskExecutorPreference(promptQueue) { await permission.prompted() } } } catch { return .cancelled }
            }
            failures[permission] = outcome?.success ?? nil
        }
        let readings = await ordered.concurrentMap { permission in (permission, await permission.currentStatus()) }
        lazy var name = responsibleName()
        return readings.compactMap { permission, status in permission.missing(when: status, to: name).map { missing in failures[permission] ?? missing } }
    }

    private func prompted() async -> PrivacyError? {
        let state = await currentStatus()
        let prompt = (state == .notDetermined || state == .indeterminate) && !Task.isCancelled ? ask : nil
        do throws(PrivacyError) {
            try await prompt?()
            return nil
        } catch .cancelled { return nil } catch { return error }
    }
}
