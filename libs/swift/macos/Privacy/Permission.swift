internal import AVFoundation
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreBluetooth
internal import CoreFoundation
internal import CoreGraphics
public import Darwin
internal import Dispatch
internal import Encoding
internal import ExecutionPolicy
public import Foundation
internal import Host
internal import IOKit.hidsystem
internal import MacOSSPI
public import Network
public import Processes
internal import Subprocess
internal import System
internal import dnssd

// --- [TYPES] ---------------------------------------------------------------------------

public struct Permission: CustomStringConvertible, Identifiable, Sendable {
    public enum Status: Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted
        case unavailable
    }

    private final class BluetoothRequest: NSObject, CBCentralManagerDelegate, Sendable {
        private let states = AsyncStream<CBManagerState>.makeStream(bufferingPolicy: .bufferingNewest(1))

        static var pending: BluetoothRequest? {
            let key = "NSBluetoothAlwaysUsageDescription"
            let purpose: String? =
                switch Permission.responsible {
                case (getpid(), _)?: Bundle.main.object(forInfoDictionaryKey: key) as? String
                case (_, let process?)?:
                    try? process.read {
                        let app = NSRunningApplication(processIdentifier: process.pid)
                        let owner = app?.bundleURL ?? app?.executableURL ?? (try? URL(filePath: process.executable(), directoryHint: .notDirectory))
                        return owner.flatMap { CFBundleCopyInfoDictionaryForURL($0 as CFURL) as? [String: Any] }?[key] as? String
                    }
                default: nil
                }
            return purpose?.isEmpty == false && CBManager.authorization == .notDetermined && !Task.isCancelled ? BluetoothRequest() : nil
        }

        func run() async {
            let manager = CBCentralManager(delegate: self, queue: Permission.promptQueue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            defer {
                manager.delegate = nil
                states.continuation.finish()
                extendLifetime(self)
            }
            _ = await states.stream.first { state in state != .unknown && state != .resetting || CBManager.authorization != .notDetermined }
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) { states.continuation.yield(central.state) }
    }

    public static let privacySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") ?? URL(filePath: "/System/Applications/System Settings.app", directoryHint: .isDirectory)

    public let id: String
    public let title: LocalizedStringResource
    public let settingsURL: URL

    private let service: String?
    private var isNamed = false
    private let read: @Sendable () -> Status
    private let ask: (@Sendable () async -> Void)?

    public init(_ id: String, title: LocalizedStringResource, pane: String, service: String? = nil, status: @escaping @Sendable () -> Status, request: (@Sendable () async -> Void)? = nil) {
        (self.id, self.title, self.service, read, ask) = (id, title, service, status, request)
        settingsURL = Self.privacySettingsURL.appending(queryItems: [URLQueryItem(name: pane, value: nil)])
    }

    private init(
        _ id: String, _ service: tcc_service_identifier, title: LocalizedStringResource, pane: String, isNamed: Bool = false, status: @escaping @Sendable (String?) -> Status? = { _ in nil },
        request: (@Sendable () async -> Void)? = nil
    ) {
        let name = service.name as String?
        self.init(id, title: title, pane: pane, service: name, status: { status(name) ?? Status(preflighting: name) }, request: request)
        self.isNamed = isNamed
    }

    public var description: String { id }
    public var isRequestable: Bool { ask != nil }
}

extension Permission: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension Permission.Status {
    init(preflighting service: String?) { self.init(preflight: service.flatMap { TCCAccessPreflight?($0 as CFString, nil) }) }

    init(preflight access: tcc_access_preflight_result?) {
        self =
            switch access {
            case .granted?: .granted
            case .denied?: .denied
            case .unknown?: .notDetermined
            case nil: .unavailable
            @unknown default: .unavailable
            }
    }

    init(screenCapture isGranted: Bool, stored: @autoclosure () -> Self) { self = isGranted ? .granted : stored().contradicted(as: .unavailable) }

    init(_ access: AVAuthorizationStatus) {
        self =
            switch access {
            case .authorized: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .unavailable
            }
    }

    init(_ access: CBManagerAuthorization) {
        self =
            switch access {
            case .allowedAlways: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .unavailable
            }
    }

    init(_ access: EPDeveloperToolStatus) {
        self =
            switch access {
            case .authorized: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .unavailable
            }
    }

    init?(_ access: IOHIDAccessType) {
        switch access {
        case kIOHIDAccessTypeGranted: self = .granted
        case kIOHIDAccessTypeDenied: self = .denied
        case kIOHIDAccessTypeUnknown: return nil
        default: self = .unavailable
        }
    }

    init(_ access: NSPasteboard.AccessBehavior) {
        self =
            switch access {
            case .alwaysAllow: .granted
            case .alwaysDeny: .denied
            case .default, .ask: .notDetermined
            @unknown default: .unavailable
            }
    }

    func contradicted(as answer: Self) -> Self { self == .granted ? answer : self }
    func restricting(if isRestricted: @autoclosure () -> Bool) -> Self { (self == .denied || self == .notDetermined) && isRestricted() ? .restricted : self }
}

extension Permission {
    public static let all: [Self] = [
        .accessibility, .screenCapture, .postEvent, .listenEvent, .appleEvents, .camera, .microphone, .pasteboard, .developerTool, .fullDiskAccess, .desktopFolder, .documentsFolder, .downloadsFolder,
        .networkVolumes, .removableVolumes, .bluetooth
    ]

    private static let responsible = (try? ProcessInstance.responsible(for: getpid())).map { pid in (pid: pid, instance: try? ProcessInstance(of: pid)) }

    static let prompting = AsyncLock()
    private static let promptQueue = DispatchSerialQueue(label: String(reflecting: Permission.self))

    // --- [INPUT]

    public static let accessibility = accessibility(of: [])

    public static let postEvent = input("postEvent", .post_event, kIOHIDRequestTypePostEvent, title: .init("Accessibility", bundle: .module), pane: "Privacy_Accessibility")
    public static let listenEvent = input("listenEvent", .listen_event, kIOHIDRequestTypeListenEvent, title: .init("Input Monitoring", bundle: .module), pane: "Privacy_ListenEvent")

    private static func input(_ id: String, _ service: tcc_service_identifier, _ event: IOHIDRequestType, title: LocalizedStringResource, pane: String) -> Self {
        Self(id, service, title: title, pane: pane, status: { _ in Status(IOHIDCheckAccess(event)) }, request: { _ = IOHIDRequestAccess(event) })
    }

    public static func accessibility(of applications: [String]) -> Self {
        let targets = Set(applications).sorted()
        let isNamed = !targets.isEmpty
        let all: String? = if #available(macOS 27.3, *) { kAXTrustedCheckTargetAllApplications as String } else { nil }
        let malformed = targets.contains { target in target.isEmpty || target == all || target.unicodeScalars.contains { $0 == "," || $0 == "\0" || $0.properties.isWhitespace } }
        let trust: (@Sendable (Bool) -> Bool)? = if #available(macOS 27.3, *), !malformed { { @Sendable prompting in isTrusted(for: targets, prompting: prompting) } } else { nil }
        let id =
            if malformed { "invalid accessibility " + targets.map { target in "\(target.utf8.count):\(target)" }.joined() } else if isNamed {
                "accessibility of \(targets.joined(separator: ", "))"
            } else { "accessibility" }
        return Self(
            id, .accessibility, title: LocalizedStringResource("Accessibility", bundle: .module), pane: "Privacy_Accessibility", isNamed: isNamed,
            status: { service in trust.map { check in accessibilityStatus(isTrusted: check(false), isNamed: isNamed, stored: Status(preflighting: service)) } ?? .unavailable },
            request: trust.map { check in { @Sendable () async -> Void in _ = check(true) } })
    }

    static func accessibilityStatus(isTrusted: Bool, isNamed: Bool, stored: @autoclosure () -> Status) -> Status {
        isTrusted ? .granted : isNamed ? .notDetermined : stored().contradicted(as: .notDetermined)
    }

    @available(macOS 27.3, *) static func isTrusted(for targets: [String], prompting: Bool = false, check: (CFDictionary?) -> Bool = AXIsProcessTrustedWithOptions) -> Bool {
        let target: Any =
            switch targets.count {
            case 0: kAXTrustedCheckTargetAllApplications
            case 1: targets[0]
            default: targets
            }
        let options: [CFString: Any] = unsafe [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): prompting, kAXTrustedCheckOptionTargetBundleIdentifier: target]
        return check(options as CFDictionary)
    }

    // --- [CAPTURE]

    public static let screenCapture = Self(
        "screenCapture", .screen_capture, title: LocalizedStringResource("Screen & System Audio Recording", bundle: .module), pane: "Privacy_ScreenCapture",
        status: { service in Status(screenCapture: CGPreflightScreenCaptureAccess(), stored: Status(preflighting: service)) }, request: { _ = CGRequestScreenCaptureAccess() })

    public static let camera = capture("camera", .camera, .video, title: .init("Camera", bundle: .module), pane: "Privacy_Camera")
    public static let microphone = capture("microphone", .microphone, .audio, title: .init("Microphone", bundle: .module), pane: "Privacy_Microphone")

    private static func capture(_ id: String, _ service: tcc_service_identifier, _ media: AVMediaType, title: LocalizedStringResource, pane: String) -> Self {
        Self(id, service, title: title, pane: pane, status: { _ in Status(AVCaptureDevice.authorizationStatus(for: media)) }, request: { _ = await AVCaptureDevice.requestAccess(for: media) })
    }

    // --- [CONNECTIVITY]

    public static let bluetooth = Self(
        "bluetooth", .bluetooth_always, title: .init("Bluetooth", bundle: .module), pane: "Privacy_Bluetooth", status: { _ in Status(CBManager.authorization) },
        request: { await BluetoothRequest.pending?.run() })

    public static func localNetworkStatus(error: NWError? = nil, unsatisfiedReason: NWPath.UnsatisfiedReason? = nil) -> Status? {
        switch (error, unsatisfiedReason) {
        case (_, .localNetworkDenied?), (.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))?, _): .denied
        case (.dns(DNSServiceErrorType(kDNSServiceErr_NoAuth))?, _): .unavailable
        default: nil
        }
    }

    // --- [APPLICATIONS]

    public static let appleEvents = Self("appleEvents", .apple_events, title: LocalizedStringResource("Automation", bundle: .module), pane: "Privacy_Automation")

    public static let pasteboard = Self(
        "pasteboard", .pasteboard, title: LocalizedStringResource("Paste from Other Apps", bundle: .module), pane: "Privacy_Pasteboard", status: { _ in Status(NSPasteboard.general.accessBehavior) },
        request: {
            let pasteboard = NSPasteboard.general
            requestPaste(pasteboard.accessBehavior, firstType: pasteboard.types?.first, read: pasteboard.data(forType:))
        })

    public static let developerTool = Self(
        "developerTool", .developer_tool, title: LocalizedStringResource("Developer Tools", bundle: .module), pane: "Privacy_DevTools", status: { _ in Status(EPDeveloperTool().authorizationStatus) },
        request: {
            let tool = EPDeveloperTool()
            _ = await tool.requestAccess()
            extendLifetime(tool)
        })

    @discardableResult static func requestPaste(
        _ behavior: NSPasteboard.AccessBehavior, firstType: @autoclosure () -> NSPasteboard.PasteboardType?, read: (NSPasteboard.PasteboardType) -> Data?
    ) -> Data? { behavior == .default ? firstType().flatMap(read) : nil }

    // --- [FILES]

    public static let fullDiskAccess = Self("fullDiskAccess", .system_policy_all_files, title: LocalizedStringResource("Full Disk Access", bundle: .module), pane: "Privacy_AllFiles")
    public static let desktopFolder = folder("desktopFolder", .system_policy_desktop_folder, .desktopDirectory)
    public static let documentsFolder = folder("documentsFolder", .system_policy_documents_folder, .documentsDirectory)
    public static let downloadsFolder = folder("downloadsFolder", .system_policy_downloads_folder, .downloadsDirectory)
    public static let networkVolumes = folder("networkVolumes", .system_policy_network_volumes)
    public static let removableVolumes = folder("removableVolumes", .system_policy_removable_volumes)

    private static func folder(_ id: String, _ service: tcc_service_identifier, _ folder: URL? = nil) -> Self {
        Self(
            id, service, title: LocalizedStringResource("Files & Folders", bundle: .module), pane: "Privacy_FilesAndFolders",
            request: folder.map { folder in
                { @Sendable () async -> Void in
                    _ = FileManager.default.enumerator(at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: [], options: .skipsSubdirectoryDescendants)?.nextObject()
                }
            })
    }

    // --- [STATUS]

    public var isRestricted: Bool { service.flatMap { TCCAccessRestricted?($0 as CFString) } == true }
    public var missing: PrivacyError? { missing(when: status()) }

    public func status(for process: audit_token_t? = nil) -> Status { status(for: process, restricted: isRestricted) }

    func status(
        for process: audit_token_t?, preflight: (String, audit_token_t) -> tcc_access_preflight_result? = { service, token in TCCAccessPreflightWithAuditToken?(service as CFString, token, nil) },
        restricted: @autoclosure () -> Bool
    ) -> Status {
        let decision: Status =
            switch (process, service) {
            case (nil, _): read()
            case (let token?, let name?) where !isNamed: Status(preflight: preflight(name, token))
            case (.some, _): .unavailable
            }
        return decision.restricting(if: restricted())
    }

    package func restricting(_ status: Status) -> Status { status.restricting(if: isRestricted) }

    public func missing(when status: Status) -> PrivacyError? { missing(when: status, to: Self.responsibleName()) }

    func missing(when reading: Status? = nil, to name: @autoclosure () -> String?) -> PrivacyError? {
        switch reading ?? status() {
        case .granted: nil
        case .denied: .denied(self, to: name())
        case .notDetermined: .notDetermined(self, to: name())
        case .restricted: .restricted(self)
        case .unavailable: .unavailable(self)
        }
    }

    private static func responsibleName() -> String? { try? responsible?.instance?.name() }

    // --- [OBSERVATION]

    public static func observe(_ permissions: Set<Self>, requiringAll: Bool = false) throws(PrivacyError) -> (changes: some AsyncSequence<[Self: Status], Never> & Sendable, unobserved: Set<Self>) {
        try observe(permissions, requiringAll: requiringAll, name: notificationName(for:), readings: DarwinNotification.readings(after:_:))
    }

    public static func observe(
        _ permissions: Set<Self>, requiringAll: Bool = false, refreshingOn events: some AsyncSequence<Void, Never> & Sendable
    ) throws(PrivacyError) -> (changes: some AsyncSequence<[Self: Status], Never> & Sendable, unobserved: Set<Self>) {
        try observe(permissions, requiringAll: requiringAll, name: notificationName(for:)) { names, read throws(HostError) in
            let notifications = try DarwinNotification.deliveries(of: names)
            let refreshes = merge(notifications.map { _ in false }, events.map { _ in true })
            let snapshots = chain(CollectionOfOne(true).async, refreshes).map { requested in (requested: requested, values: read()) }.prefix { _ in !Task.isCancelled }
            return snapshots.removeDuplicates { previous, next in !next.requested && previous.values == next.values }.map(\.values).singleReader()
        }
    }

    static func observe<Changes: AsyncSequence<[Self: Status], Never> & Sendable>(
        _ permissions: Set<Self>, requiringAll: Bool, name: (String) -> String?, restricted: @escaping @Sendable (Self) -> Bool = \.isRestricted,
        readings: (Set<String>, @escaping @Sendable () -> [Self: Status]) throws(HostError) -> Changes
    ) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Self>) {
        let names = Dictionary(uniqueKeysWithValues: Set(permissions.lazy.compactMap(\.service)).compactMap { service in name(service).map { name in (service, name) } })
        let unobserved = permissions.filter { permission in permission.service.flatMap { service in names[service] } == nil }
        try (requiringAll ? unobserved.first : nil).map(PrivacyError.notificationUnavailable)?.raise()
        let changes = try PrivacyError.catching(
            readings(Set(names.values)) {
                let pending = permissions.lazy.filter { _ in !Task.isCancelled }
                return Dictionary(uniqueKeysWithValues: pending.map { permission in (permission, permission.status(for: nil, restricted: restricted(permission))) })
            }, as: PrivacyError.host)
        return (changes, unobserved)
    }

    static func notificationName(length count: Int32, fill: (inout [CChar], Int) -> Int32) -> String? {
        let length = Int(count)
        var bytes = [CChar](repeating: 0, count: (1..<512).contains(length) ? length + 1 : 0)
        let capacity = bytes.count
        let isWhole = capacity > 0 && fill(&bytes, capacity) == count && bytes.firstIndex(of: 0) == length
        return isWhole ? String(validating: bytes.prefix(length), as: UTF8.self) : nil
    }

    private static func notificationName(for service: String) -> String? {
        switch unsafe (tcc_service_singleton_for_CF_name, tcc_authorization_changed_for_service_notification_name) {
        case (let lookup?, let read?):
            unsafe lookup(service as CFString).flatMap { singleton in notificationName(length: unsafe read(singleton, nil, 0)) { bytes, capacity in unsafe read(singleton, &bytes, capacity) } }
        default: nil
        }
    }

    // --- [REQUESTS]

    @concurrent @discardableResult public static func request(_ permissions: [Self], forResponsibleProcess: Bool = false) async -> [PrivacyError] {
        await request(permissions, forResponsibleProcess: forResponsibleProcess, caller: getpid(), responsiblePID: { responsible?.pid }, responsibleName: responsibleName)
    }

    static func request(_ permissions: [Self], forResponsibleProcess: Bool, caller: pid_t, responsiblePID: () -> pid_t?, responsibleName: () -> String?) async -> [PrivacyError] {
        let ordered = permissions.uniqued(on: \.id)
        let turn = !Task.isCancelled && ordered.contains(where: \.isRequestable) && (forResponsibleProcess || responsiblePID() == caller) ? prompting : nil
        _ = try? await turn?.withLock {
            await withTaskExecutorPreference(promptQueue) {
                await ordered.lazy.filter(\.isRequestable).async.forEach { permission in
                    let ask = permission.status() == .notDetermined && !Task.isCancelled ? permission.ask : nil
                    await ask?()
                }
            }
        }
        lazy var name = responsibleName()
        return ordered.compactMap { permission in permission.missing(to: name) }
    }

    // --- [RESETTING]

    public func reset(for application: String, within limit: Duration = .seconds(5)) async throws(ProcessError) {
        try await Configuration(executable: .path("/usr/bin/tccutil"), arguments: Arguments(resetArguments(for: application))).output(within: limit)
    }

    func resetArguments(for application: String) throws(ProcessError) -> [String] {
        let raw = try ProcessError.require(service, or: .system(.notSupported))
        let name = String(raw.trimmingPrefix("kTCCService"))
        try ProcessError.require(name != "All" && [name, application].allSatisfy { operand in !operand.isEmpty && !operand.utf8.contains(0) }, .system(.invalidArgument))
        return ["reset", name, application]
    }
}
