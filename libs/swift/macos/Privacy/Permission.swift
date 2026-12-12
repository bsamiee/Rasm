internal import AVFoundation
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CoreGraphics
package import CoreServices.AE
package import Darwin
internal import Dispatch
package import Errors
package import Foundation
internal import Host
internal import IOKit.hidsystem
internal import PrivateSPI
internal import Processes
internal import System
internal import Trust

// --- [SERVICES] ------------------------------------------------------------------------

package enum Permission: String, CaseIterable, Hashable, Sendable {
    // --- [TYPES]

    package enum Status: Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted

        fileprivate init(_ access: TCCAccessPreflightResult) {
            self =
                switch access {
                case .granted: .granted
                case .denied: .denied
                default: .notDetermined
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

    private static let responsible = Result { () throws(Errno) -> pid_t in try ProcessResponsibility.responsible(for: getpid()) }

    private var traits: (service: String, anchor: String, check: (() -> Status?)?, request: (() async -> Bool)?) {
        switch self {
        case .accessibility:
            (
                "kTCCServiceAccessibility", "Privacy_Accessibility", { AXIsProcessTrusted() ? .granted : nil },
                { unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) }
            )
        case .screenCapture: ("kTCCServiceScreenCapture", "Privacy_ScreenCapture", { CGPreflightScreenCaptureAccess() ? .granted : nil }, { CGRequestScreenCaptureAccess() })
        case .postEvent: ("kTCCServicePostEvent", "Privacy_Accessibility", { Self.hidStatus(kIOHIDRequestTypePostEvent) }, { IOHIDRequestAccess(kIOHIDRequestTypePostEvent) })
        case .listenEvent: ("kTCCServiceListenEvent", "Privacy_ListenEvent", { Self.hidStatus(kIOHIDRequestTypeListenEvent) }, { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) })
        case .appleEvents: ("kTCCServiceAppleEvents", "Privacy_Automation", nil, nil)
        case .camera: ("kTCCServiceCamera", "Privacy_Camera", { Self.captureStatus(.video) }, { await AVCaptureDevice.requestAccess(for: .video) })
        case .microphone: ("kTCCServiceMicrophone", "Privacy_Microphone", { Self.captureStatus(.audio) }, { await AVCaptureDevice.requestAccess(for: .audio) })
        case .pasteboard:
            (
                "kTCCServicePasteboard", "Privacy_Pasteboard",
                {
                    switch NSPasteboard.general.accessBehavior {
                    case .alwaysAllow: .granted
                    case .alwaysDeny: .denied
                    case .ask: .notDetermined
                    case .default: nil
                    @unknown default: nil
                    }
                }, nil
            )
        case .developerTool: ("kTCCServiceDeveloperTool", "Privacy_DevTools", nil, nil)
        case .fullDiskAccess: ("kTCCServiceSystemPolicyAllFiles", "Privacy_AllFiles", nil, nil)
        case .desktopFolder: ("kTCCServiceSystemPolicyDesktopFolder", "Privacy_FilesAndFolders", nil, nil)
        case .documentsFolder: ("kTCCServiceSystemPolicyDocumentsFolder", "Privacy_FilesAndFolders", nil, nil)
        case .downloadsFolder: ("kTCCServiceSystemPolicyDownloadsFolder", "Privacy_FilesAndFolders", nil, nil)
        case .networkVolumes: ("kTCCServiceSystemPolicyNetworkVolumes", "Privacy_FilesAndFolders", nil, nil)
        case .removableVolumes: ("kTCCServiceSystemPolicyRemovableVolumes", "Privacy_FilesAndFolders", nil, nil)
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

    private var preflight: Status {
        switch (self, Status(TCCAccessPreflight(traits.service as CFString, nil))) {
        case (.accessibility, .granted): .denied
        case (_, let status): status
        }
    }

    private func restricting(_ status: Status) -> Status { status != .granted && TCCAccessRestricted(traits.service as CFString) ? .restricted : status }

    private var notificationName: String? {
        unsafe tcc_service_singleton_for_CF_name(traits.service as CFString).flatMap { service in
            switch Int(unsafe tcc_authorization_changed_for_service_notification_name(service, nil, 0)) {
            case let length where length > 0:
                String(unsafeUninitializedCapacity: length + 1) { bytes in
                    unsafe bytes.withMemoryRebound(to: CChar.self) { name in
                        Int(unsafe tcc_authorization_changed_for_service_notification_name(service, name.baseAddress, name.count)) == length ? length : 0
                    }
                }
            case _: nil
            }
        }
    }

    package var settingsURL: URL { URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(traits.anchor)") ?? URL(filePath: "/System/Applications/System Settings.app") }

    package var status: Status { restricting(traits.check?() ?? preflight) }

    package func status(for auditToken: audit_token_t) -> Status { restricting(Status(TCCAccessPreflightWithAuditToken(traits.service as CFString, auditToken, nil))) }

    package static func appleEventsStatus(
        of target: NSAppleEventDescriptor, eventClass: AEEventClass = AEEventClass(typeWildCard), eventID: AEEventID = AEEventID(typeWildCard), prompt: Bool = false
    ) -> Status {
        let status: Status =
            switch unsafe AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompt) {
            case noErr: .granted
            case OSStatus(errAEEventNotPermitted): .denied
            case OSStatus(errAEEventWouldRequireUserConsent): .notDetermined
            default: appleEvents.preflight
            }
        return appleEvents.restricting(status)
    }

    package var missing: DomainError<PrivacyReason>? {
        let reason: PrivacyReason? =
            switch (status, Self.responsible) {
            case (.granted, _): nil
            case (.restricted, _): .restricted(settings: settingsURL)
            case (_, .failure(let error)): .system(error)
            case (.denied, .success(let responsible)): .denied(responsible: ProcessInstance.name(of: responsible), settings: settingsURL)
            case (.notDetermined, .success(let responsible)): .unknown(responsible: ProcessInstance.name(of: responsible), settings: settingsURL)
            }
        return reason.map { reason in DomainError(subject: rawValue, reason: reason) }
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent package static func request(_ permissions: [Self]) async -> [DomainError<PrivacyReason>] {
        await withTaskExecutorPreference(requests) {
            await (responsible == .success(getpid()) ? permissions : []).filter { permission in permission.status == .notDetermined }.compactMap(\.traits.request).async.reduce(into: ()) {
                _, request in _ = await request()
            }
            return permissions.compactMap(\.missing)
        }
    }

    package static func changes(of permissions: [Self]) throws(DomainError<PrivacyReason>) -> some AsyncSequence<[Self: Status], Never> & Sendable {
        let tracked = Set(permissions)
        let names = try tracked.map { permission throws(DomainError<PrivacyReason>) -> String in
            switch permission.notificationName {
            case let name? where !name.isEmpty: name
            case .some, nil: throw .init(subject: permission.rawValue, reason: .notificationUnavailable)
            }
        }
        let wakes = try DomainError<PrivacyReason>.catching(subject: String(describing: Self.self), as: PrivacyReason.notify) { () throws(NotifyStatus) in try DarwinNotification.observe(names) }
        return chain([()].async, wakes).map { _ in Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status) }) }.removeDuplicates()
    }
}
