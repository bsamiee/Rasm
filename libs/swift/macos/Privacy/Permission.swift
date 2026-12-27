internal import AVFoundation
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Darwin
internal import Dispatch
internal import Encoding
internal import ExecutionPolicy
public import Foundation
internal import Host
internal import IOKit.hidsystem
internal import MacOSSPI
public import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Permission: CustomStringConvertible, Identifiable, Sendable {
    public enum Status: Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted
    }

    public let id: String
    public let title: LocalizedStringResource
    public let settingsURL: URL

    private let service: String?
    private let read: @Sendable () -> Status
    private let ask: (@Sendable () async -> Void)?

    public init(_ id: String, title: LocalizedStringResource, pane: String, service: String? = nil, status: @escaping @Sendable () -> Status, request: (@Sendable () async -> Void)? = nil) {
        (self.id, self.title, self.service, read, ask) = (id, title, service, status, request)
        settingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)") ?? URL(filePath: "/System/Applications/System Settings.app")
    }

    private init(
        _ id: String, _ service: tcc_service_identifier, title: LocalizedStringResource, pane: String, status: @escaping @Sendable () -> Status? = { nil }, request: (@Sendable () async -> Void)? = nil
    ) { self.init(id, title: title, pane: pane, service: service.name as String?, status: { status() ?? Status(preflighting: service.name) }, request: request) }

    public var description: String { id }

    public var isRequestable: Bool { ask != nil }
}

extension Permission: Hashable {
    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension Permission.Status {
    fileprivate init(_ access: tcc_access_preflight_result) {
        self =
            switch access {
            case .granted: .granted
            case .denied: .denied
            case .unknown: .notDetermined
            @unknown default: .notDetermined
            }
    }

    fileprivate init(preflighting service: CFString?) {
        self = if #_hasSymbol(TCCAccessPreflight) { service.map { service in Self(TCCAccessPreflight(service, nil)) } ?? .notDetermined } else { .notDetermined }
    }

    fileprivate init(_ access: AVAuthorizationStatus) {
        self =
            switch access {
            case .authorized: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .notDetermined
            }
    }

    fileprivate init(_ access: EPDeveloperToolStatus) {
        self =
            switch access {
            case .authorized: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .notDetermined
            }
    }

    fileprivate init?(_ access: IOHIDAccessType) {
        switch access {
        case kIOHIDAccessTypeGranted: self = .granted
        case kIOHIDAccessTypeDenied: self = .denied
        default: return nil
        }
    }

    fileprivate init(_ access: NSPasteboard.AccessBehavior) {
        self =
            switch access {
            case .alwaysAllow: .granted
            case .alwaysDeny: .denied
            case .default, .ask: .notDetermined
            @unknown default: .notDetermined
            }
    }
}

extension Permission {
    private static let responsible = Result { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: getpid()) }

    private static let prompting = AsyncLock()

    private static let promptQueue = DispatchSerialQueue(label: String(reflecting: Permission.self))

    // --- [INPUT]

    public static let accessibility = accessibility(of: [])

    public static func accessibility(of applications: [String]) -> Self {
        Self(
            applications.isEmpty ? "accessibility" : "accessibility of \(applications.sorted().joined(separator: ", "))", .accessibility,
            title: LocalizedStringResource("Accessibility", bundle: .module), pane: "Privacy_Accessibility",
            status: { accessibilityStatus(isTrusted: isTrusted(for: applications), isNamed: !applications.isEmpty, stored: Status(preflighting: tcc_service_identifier.accessibility.name)) },
            request: { _ = isTrusted(for: applications, prompting: true) })
    }

    static func accessibilityStatus(isTrusted: Bool, isNamed: Bool, stored: @autoclosure () -> Status) -> Status {
        switch (isTrusted, isNamed) {
        case (true, _): return .granted
        case (false, true): return .notDetermined
        case (false, false):
            let everyApplication = stored()
            return everyApplication == .granted ? .notDetermined : everyApplication
        }
    }

    private static func isTrusted(for applications: [String], prompting: Bool = false) -> Bool {
        var options: [CFString: Any] = unsafe [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): prompting]
        if #available(macOS 27.3, *) { options[kAXTrustedCheckOptionTargetBundleIdentifier] = applications.isEmpty ? [kAXTrustedCheckTargetAllApplications as String] : applications }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    public static let postEvent = Self(
        "postEvent", .post_event, title: LocalizedStringResource("Accessibility", bundle: .module), pane: "Privacy_Accessibility", status: { Status(IOHIDCheckAccess(kIOHIDRequestTypePostEvent)) },
        request: { _ = IOHIDRequestAccess(kIOHIDRequestTypePostEvent) })

    public static let listenEvent = Self(
        "listenEvent", .listen_event, title: LocalizedStringResource("Input Monitoring", bundle: .module), pane: "Privacy_ListenEvent",
        status: { Status(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)) }, request: { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) })

    // --- [CAPTURE]

    public static let screenCapture = Self(
        "screenCapture", .screen_capture, title: LocalizedStringResource("Screen & System Audio Recording", bundle: .module), pane: "Privacy_ScreenCapture",
        status: { CGPreflightScreenCaptureAccess() ? .granted : nil }, request: { _ = CGRequestScreenCaptureAccess() })

    public static let camera = Self(
        "camera", .camera, title: LocalizedStringResource("Camera", bundle: .module), pane: "Privacy_Camera", status: { Status(AVCaptureDevice.authorizationStatus(for: .video)) },
        request: { _ = await AVCaptureDevice.requestAccess(for: .video) })

    public static let microphone = Self(
        "microphone", .microphone, title: LocalizedStringResource("Microphone", bundle: .module), pane: "Privacy_Microphone", status: { Status(AVCaptureDevice.authorizationStatus(for: .audio)) },
        request: { _ = await AVCaptureDevice.requestAccess(for: .audio) })

    // --- [APPLICATIONS]

    public static let appleEvents = Self("appleEvents", .apple_events, title: LocalizedStringResource("Automation", bundle: .module), pane: "Privacy_Automation")

    public static let pasteboard = Self(
        "pasteboard", .pasteboard, title: LocalizedStringResource("Paste from Other Apps", bundle: .module), pane: "Privacy_Pasteboard", status: { Status(NSPasteboard.general.accessBehavior) },
        request: {
            let pasteboard = NSPasteboard.general
            switch pasteboard.accessBehavior {
            case .default: pasteboard.types?.prefix(1).forEach { type in _ = pasteboard.data(forType: type) }
            case .ask, .alwaysAllow, .alwaysDeny: ()
            @unknown default: ()
            }
        })

    public static let developerTool = Self(
        "developerTool", .developer_tool, title: LocalizedStringResource("Developer Tools", bundle: .module), pane: "Privacy_DevTools", status: { Status(EPDeveloperTool().authorizationStatus) },
        request: {
            let tool = EPDeveloperTool()
            _ = await tool.requestAccess()
            withExtendedLifetime(tool) {}
        })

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
            request: folder.map { folder in { @Sendable () async -> Void in _ = Result { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } } })
    }

    public static let all: [Self] = [
        .accessibility, .screenCapture, .postEvent, .listenEvent, .appleEvents, .camera, .microphone, .pasteboard, .developerTool, .fullDiskAccess, .desktopFolder, .documentsFolder, .downloadsFolder,
        .networkVolumes, .removableVolumes
    ]

    // --- [STATUS]

    public var isRestricted: Bool { service.map { service in if #_hasSymbol(TCCAccessRestricted) { TCCAccessRestricted(service as CFString) } else { false } } ?? false }

    public func status(for process: audit_token_t? = nil) -> Status {
        let access: Status =
            switch (process, service) {
            case (nil, _): read()
            case (let token?, let service?): if #_hasSymbol(TCCAccessPreflightWithAuditToken) { Status(TCCAccessPreflightWithAuditToken(service as CFString, token, nil)) } else { .notDetermined }
            case (_?, nil): .notDetermined
            }
        return restricting(access)
    }

    package func restricting(_ status: Status) -> Status { status != .granted && isRestricted ? .restricted : status }

    private var changeNotification: String? {
        switch unsafe (tcc_service_singleton_for_CF_name, tcc_authorization_changed_for_service_notification_name, service) {
        case (let lookup?, let read?, let service?):
            unsafe lookup(service as CFString).flatMap { service -> String? in
                var name = [CChar](repeating: 0, count: max(0, Int(unsafe read(service, nil, 0))) + 1)
                return unsafe Int(read(service, &name, name.count)) == name.count - 1 && name.count > 1 ? String(validating: name.dropLast(), as: UTF8.self) : nil
            }
        case (_, _, _): nil
        }
    }

    public static func changes(of permissions: Set<Self>) throws(PrivacyError) -> some AsyncSequence<[Self: Status], Never> & Sendable {
        let names = try permissions.map { permission throws(PrivacyError) in
            switch permission.changeNotification {
            case let name?: name
            case nil: throw .notificationUnavailable(permission)
            }
        }
        return try PrivacyError.catching(
            DarwinNotification.readings(after: Set(names)) { Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status()) }) }, as: PrivacyError.host)
    }

    // --- [RESETTING]

    func resetArguments(for application: String) throws(ProcessError) -> [String] {
        switch (service, application.isEmpty) {
        case (nil, _): throw .system(.notSupported)
        case (_?, true): throw .system(.invalidArgument)
        case (let service?, false): ["reset", String(service.trimmingPrefix("kTCCService")), application]
        }
    }

    public func reset(for application: String, within limit: Duration = .seconds(5)) async throws(ProcessError) {
        try await Configuration(executable: .path("/usr/bin/tccutil"), arguments: Arguments(resetArguments(for: application))).output(within: limit)
    }

    // --- [REQUESTS]

    @concurrent @discardableResult public static func request(_ permissions: [Self], forResponsibleProcess: Bool = false) async -> [PrivacyError] {
        let named = Array(permissions.uniqued())
        let asked = forResponsibleProcess || responsible == .success(getpid()) ? named : []
        _ = await Result { () async throws(CancellationError) in
            try await prompting.withLock { () async throws(CancellationError) in
                await withTaskExecutorPreference(promptQueue) {
                    await asked.async.filter { permission in !Task.isCancelled && permission.status() == .notDetermined }.forEach { permission in await permission.ask?() }
                }
            }
        }
        return named.compactMap(\.missing)
    }

    public var missing: PrivacyError? {
        switch status() {
        case .granted: nil
        case .denied: .denied(self, to: Self.responsibleName)
        case .notDetermined: .notDetermined(self, to: Self.responsibleName)
        case .restricted: .restricted(self)
        }
    }

    private static var responsibleName: String? { responsible[case: \.success].flatMap(ProcessInstance.name(of:)) }
}
