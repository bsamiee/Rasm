internal import AVFoundation
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CoreGraphics
public import CoreServices.AE
public import Darwin
internal import Dispatch
public import Errors
public import Foundation
internal import Host
internal import IOKit.hidsystem
internal import PrivateSPI.TCC
internal import Processes
public import System
internal import Trust

// --- [SERVICES] ------------------------------------------------------------------------

public enum Permission: String, CaseIterable, Hashable, Sendable {
    // --- [TYPES]

    public enum Status: Equatable, Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted

        fileprivate init(_ access: TCCStatus, restricted: Bool) {
            self =
                switch access {
                    case .granted: .granted
                    case .denied: restricted ? .restricted : .denied
                    case .unknown: restricted ? .restricted : .notDetermined
                }
        }
    }

    // --- [CASES]

    case accessibility
    case screenCapture
    case postEvent
    case listenEvent
    case appleEvents
    case camera
    case microphone
    case pasteboard
    case developerTool
    case fullDiskAccess
    case desktopFolder
    case documentsFolder
    case downloadsFolder
    case networkVolumes
    case removableVolumes

    // --- [STATE]

    public static let responsibleProcess: Result<pid_t, Errno> = Result { () throws(Errno) -> pid_t in
        try ProcessResponsibility.responsible(for: getpid())
    }

    private var descriptor:
        (
            service: TCCService,
            anchor: String,
            publicStatus: (@Sendable () -> Status?)?,
            request: (@Sendable () async -> Bool)?,
        )
    {
        switch self {
            case .accessibility:
                (
                    .accessibility,
                    "Privacy_Accessibility",
                    { AXIsProcessTrusted() ? .granted : nil },
                    { unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                )
            case .screenCapture:
                (
                    .screenCapture,
                    "Privacy_ScreenCapture",
                    { CGPreflightScreenCaptureAccess() ? .granted : nil },
                    { CGRequestScreenCaptureAccess() },
                )
            case .postEvent:
                (
                    .postEvent,
                    "Privacy_Accessibility",
                    { Self.hidStatus(kIOHIDRequestTypePostEvent) },
                    { IOHIDRequestAccess(kIOHIDRequestTypePostEvent) },
                )
            case .listenEvent:
                (
                    .listenEvent,
                    "Privacy_ListenEvent",
                    { Self.hidStatus(kIOHIDRequestTypeListenEvent) },
                    { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) },
                )
            case .appleEvents:
                (
                    .appleEvents,
                    "Privacy_Automation",
                    nil,
                    nil,
                )
            case .camera:
                (
                    .camera,
                    "Privacy_Camera",
                    { Self.captureStatus(.video) },
                    { await AVCaptureDevice.requestAccess(for: .video) },
                )
            case .microphone:
                (
                    .microphone,
                    "Privacy_Microphone",
                    { Self.captureStatus(.audio) },
                    { await AVCaptureDevice.requestAccess(for: .audio) },
                )
            case .pasteboard:
                (
                    .pasteboard,
                    "Privacy_Pasteboard",
                    { Self.pasteboardStatus() },
                    nil,
                )
            case .developerTool: (.developerTool, "Privacy_DevTools", nil, nil)
            case .fullDiskAccess: (.allFiles, "Privacy_AllFiles", nil, nil)
            case .desktopFolder: (.desktopFolder, "Privacy_FilesAndFolders", nil, nil)
            case .documentsFolder: (.documentsFolder, "Privacy_FilesAndFolders", nil, nil)
            case .downloadsFolder: (.downloadsFolder, "Privacy_FilesAndFolders", nil, nil)
            case .networkVolumes: (.networkVolumes, "Privacy_FilesAndFolders", nil, nil)
            case .removableVolumes: (.removableVolumes, "Privacy_FilesAndFolders", nil, nil)
        }
    }

    private static func hidStatus(_ type: IOHIDRequestType) -> Status? {
        switch IOHIDCheckAccess(type) {
            case kIOHIDAccessTypeGranted: .granted
            case kIOHIDAccessTypeDenied: .denied
            default: nil
        }
    }

    private static func captureStatus(_ mediaType: AVMediaType) -> Status {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
            case .authorized: .granted
            case .denied: .denied
            case .restricted: .restricted
            case .notDetermined: .notDetermined
            @unknown default: .notDetermined
        }
    }

    private static func pasteboardStatus() -> Status? {
        switch NSPasteboard.general.accessBehavior {
            case .alwaysAllow: .granted
            case .alwaysDeny: .denied
            case .ask: .notDetermined
            case .default: nil
            @unknown default: nil
        }
    }

    public var settingsURL: URL {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.settings.PrivacySecurity.extension"
        components.queryItems = [URLQueryItem(name: descriptor.anchor, value: nil)]
        return components.url ?? URL(filePath: "/System/Applications/System Settings.app")
    }

    public var isRestricted: Bool {
        rasm_tcc_restricted_check(descriptor.service)
    }

    public var status: Status {
        let current = descriptor
        let restricted = isRestricted
        if let resolved = current.publicStatus?() {
            return switch resolved {
                case .granted: .granted
                case .restricted: .restricted
                case .denied: restricted ? .restricted : .denied
                case .notDetermined: restricted ? .restricted : .notDetermined
            }
        }
        let resolved = Status(rasm_tcc_preflight_check(current.service), restricted: restricted)
        return switch (self, resolved) {
            case (.accessibility, .granted): restricted ? .restricted : .denied
            case (_, let resolved): resolved
        }
    }

    public func status(for auditToken: audit_token_t) -> Status {
        Status(rasm_tcc_audit_token_preflight_check(descriptor.service, auditToken), restricted: isRestricted)
    }

    public static func appleEventsStatus(
        forTarget address: NSAppleEventDescriptor,
        eventClass: AEEventClass = AEEventClass(typeWildCard),
        eventID: AEEventID = AEEventID(typeWildCard),
        prompt: Bool = false,
    ) -> Status {
        let restricted = Self.appleEvents.isRestricted
        return switch unsafe AEDeterminePermissionToAutomateTarget(address.aeDesc, eventClass, eventID, prompt) {
            case noErr: .granted
            case OSStatus(errAEEventNotPermitted): restricted ? .restricted : .denied
            case OSStatus(errAEEventWouldRequireUserConsent): restricted ? .restricted : .notDetermined
            default: Status(rasm_tcc_preflight_check(.appleEvents), restricted: restricted)
        }
    }

    public static func appleEventsStatus(
        forTargetBundleIdentifier bundleIdentifier: String,
        eventClass: AEEventClass = AEEventClass(typeWildCard),
        eventID: AEEventID = AEEventID(typeWildCard),
        prompt: Bool = false,
    ) -> Status {
        appleEventsStatus(
            forTarget: NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier),
            eventClass: eventClass,
            eventID: eventID,
            prompt: prompt,
        )
    }

    public static func appleEventsStatus(
        forTargetProcessIdentifier pid: pid_t,
        eventClass: AEEventClass = AEEventClass(typeWildCard),
        eventID: AEEventID = AEEventID(typeWildCard),
        prompt: Bool = false,
    ) -> Status {
        appleEventsStatus(
            forTarget: NSAppleEventDescriptor(processIdentifier: pid),
            eventClass: eventClass,
            eventID: eventID,
            prompt: prompt,
        )
    }

    public var missing: DomainError<PrivacyReason>? {
        let current = status
        let reason: PrivacyReason? =
            switch (current, Self.responsibleProcess.map(ProcessInstance.name(of:))) {
                case (.granted, _): nil
                case (.restricted, _): .restricted(settings: settingsURL)
                case (_, .failure(let error)): .system(error)
                case (.denied, .success(let responsible)): .denied(responsible: responsible, settings: settingsURL)
                case (.notDetermined, .success(let responsible)): .unknown(responsible: responsible, settings: settingsURL)
            }
        return reason.map { reason in DomainError<PrivacyReason>(subject: rawValue, reason: reason) }
    }

    private func notificationName() throws(DomainError<PrivacyReason>) -> String {
        guard let name = rasm_tcc_service_notification_name_copy(descriptor.service) as String?, !name.isEmpty else {
            throw DomainError<PrivacyReason>(subject: rawValue, reason: .notificationUnavailable)
        }
        return name
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent
    public static func request(_ permissions: [Self]) async throws(AggregateError<DomainError<PrivacyReason>>) {
        let failures: [DomainError<PrivacyReason>] = await withTaskExecutorPreference(requests) {
            if responsibleProcess == .success(getpid()) {
                for permission in permissions where permission.status == .notDetermined {
                    _ = await permission.descriptor.request?()
                }
            }
            return permissions.compactMap(\.missing)
        }
        if let aggregated = AggregateError(failures) { throw aggregated }
    }

    public static func changes(of permissions: [Self]) throws(DomainError<PrivacyReason>) -> some AsyncSequence<[Self: Status], Never> & Sendable {
        let requested = Set(permissions)
        let tracked = allCases.filter(requested.contains)
        let names = try tracked.map { permission throws(DomainError<PrivacyReason>) -> String in try permission.notificationName() }
        let wakes = try observeNotifications(names)
        let snapshot: @Sendable () -> [Self: Status] = {
            Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status) })
        }
        return chain([snapshot()].async, wakes.map { _ in snapshot() }).removeDuplicates()
    }

    private static func observeNotifications(_ names: [String]) throws(DomainError<PrivacyReason>) -> AsyncStream<Void> {
        do throws(NotifyStatus) {
            return try DarwinNotification.observe(names)
        } catch {
            throw DomainError<PrivacyReason>(subject: String(describing: Self.self), reason: .notify(error))
        }
    }
}
