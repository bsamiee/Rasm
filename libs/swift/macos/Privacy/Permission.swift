@unsafe @preconcurrency import ApplicationServices.HIServices
import AsyncAlgorithms
import CoreGraphics
import Darwin
import Dispatch
package import Errors
package import Foundation
import Host
import IOKit.hidsystem
import PrivateSPI.TCC
import Processes
package import System
import Trust

// --- [SERVICES] ------------------------------------------------------------------------

package enum Permission: String, CaseIterable, Hashable, Sendable {
    // --- [TYPES]

    package enum Status: Equatable, Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted

        fileprivate init(_ access: TCCStatus, restricted: Bool) {
            self =
                switch access {
                    case .granted: .granted
                    case .denied: restricted ? .restricted : .denied
                    default: restricted ? .restricted : .notDetermined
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

    package static let responsibleProcess: Result<pid_t, Errno> = Result { () throws(Errno) -> pid_t in
        try ProcessResponsibility.responsible(for: getpid())
    }

    private static let settingsBase: URL = {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") else {
            preconditionFailure("Privacy & Security settings URL is malformed")
        }
        return settings
    }()

    private var descriptor:
        (
            service: @Sendable () -> CFString?,
            anchor: String,
            publicStatus: (@Sendable () -> Bool?)?,
            request: (@Sendable () -> Bool)?,
        )
    {
        switch self {
            case .accessibility:
                (
                    { rasm_tcc_service_key_accessibility_get() },
                    "Privacy_Accessibility",
                    { AXIsProcessTrusted() ? true : nil },
                    { unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                )
            case .screenCapture:
                (
                    { rasm_tcc_service_key_screen_capture_get() },
                    "Privacy_ScreenCapture",
                    { CGPreflightScreenCaptureAccess() ? true : nil },
                    CGRequestScreenCaptureAccess,
                )
            case .postEvent:
                (
                    { rasm_tcc_service_key_post_event_get() },
                    "Privacy_Accessibility",
                    { Self.hidStatus(kIOHIDRequestTypePostEvent) },
                    { IOHIDRequestAccess(kIOHIDRequestTypePostEvent) },
                )
            case .listenEvent:
                (
                    { rasm_tcc_service_key_listen_event_get() },
                    "Privacy_ListenEvent",
                    { Self.hidStatus(kIOHIDRequestTypeListenEvent) },
                    { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) },
                )
            case .appleEvents: ({ rasm_tcc_service_key_apple_events_get() }, "Privacy_Automation", nil, nil)
            case .camera: ({ rasm_tcc_service_key_camera_get() }, "Privacy_Camera", nil, nil)
            case .microphone: ({ rasm_tcc_service_key_microphone_get() }, "Privacy_Microphone", nil, nil)
            case .pasteboard: ({ rasm_tcc_service_key_pasteboard_get() }, "Privacy_Pasteboard", nil, nil)
            case .developerTool: ({ rasm_tcc_service_key_developer_tool_get() }, "Privacy_DevTools", nil, nil)
            case .fullDiskAccess: ({ rasm_tcc_service_key_system_policy_all_files_get() }, "Privacy_AllFiles", nil, nil)
            case .desktopFolder: ({ rasm_tcc_service_key_system_policy_desktop_folder_get() }, "Privacy_FilesAndFolders", nil, nil)
            case .documentsFolder: ({ rasm_tcc_service_key_system_policy_documents_folder_get() }, "Privacy_FilesAndFolders", nil, nil)
            case .downloadsFolder: ({ rasm_tcc_service_key_system_policy_downloads_folder_get() }, "Privacy_FilesAndFolders", nil, nil)
            case .networkVolumes: ({ rasm_tcc_service_key_system_policy_network_volumes_get() }, "Privacy_FilesAndFolders", nil, nil)
            case .removableVolumes: ({ rasm_tcc_service_key_system_policy_removable_volumes_get() }, "Privacy_FilesAndFolders", nil, nil)
        }
    }

    private static func hidStatus(_ type: IOHIDRequestType) -> Bool? {
        switch IOHIDCheckAccess(type) {
            case kIOHIDAccessTypeGranted: true
            case kIOHIDAccessTypeDenied: false
            default: nil
        }
    }

    package var settingsURL: URL {
        Self.settingsBase.appending(queryItems: [URLQueryItem(name: descriptor.anchor, value: nil)])
    }

    package var isRestricted: Bool {
        descriptor.service().map(rasm_tcc_restricted_check) ?? false
    }

    package var status: Status {
        let current = descriptor
        if let outcome = current.publicStatus?() {
            return outcome ? .granted : (isRestricted ? .restricted : .denied)
        }
        let restricted = isRestricted
        let preflight = current.service().map { service in Status(rasm_tcc_preflight_check(service), restricted: restricted) }
        return switch (self, preflight, restricted) {
            case (.accessibility, .granted, true): .restricted
            case (.accessibility, .granted, false): .denied
            case (_, let resolved?, _): resolved
            case (_, nil, true): .restricted
            case (_, nil, false): .notDetermined
        }
    }

    package func status(for auditToken: audit_token_t) -> Status {
        let restricted = isRestricted
        return descriptor.service().map { service in
            Status(rasm_tcc_audit_token_preflight_check(service, AuditToken(val: auditToken.val)), restricted: restricted)
        } ?? (restricted ? .restricted : .notDetermined)
    }

    package var missing: PrivacyError? {
        let current = status
        let reason: PrivacyError.Reason? =
            switch (current, Self.responsibleProcess.map(ProcessInstance.name(of:))) {
                case (.granted, _): nil
                case (.restricted, _): .restricted(settings: settingsURL)
                case (_, .failure(let error)): .system(error)
                case (.denied, .success(let responsible)): .denied(responsible: responsible, settings: settingsURL)
                case (.notDetermined, .success(let responsible)): .unknown(responsible: responsible, settings: settingsURL)
            }
        return reason.map { reason in PrivacyError(subject: rawValue, reason: reason) }
    }

    private func notificationName() throws(PrivacyError) -> String {
        guard let service = descriptor.service() else {
            throw PrivacyError(subject: rawValue, reason: .notificationUnavailable)
        }
        var required = 0
        guard unsafe rasm_tcc_service_notification_name_read(service, nil, 0, &required) == .ok, required > 0 else {
            throw PrivacyError(subject: rawValue, reason: .notificationUnavailable)
        }
        var buffer = [UInt8](repeating: 0, count: required + 1)
        var written = 0
        let status = buffer.withUnsafeMutableBytes { raw in
            unsafe rasm_tcc_service_notification_name_read(service, raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count, &written)
        }
        let bytes = buffer.prefix(written).prefix { byte in byte != 0 }
        guard status == .ok, written == required, let decoded = String(validating: bytes, as: UTF8.self), !decoded.isEmpty else {
            throw PrivacyError(subject: rawValue, reason: .notificationUnavailable)
        }
        return decoded
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent
    package static func request(_ permissions: [Self]) async throws(AggregateError<PrivacyError>) {
        let failures: [PrivacyError] = await withTaskExecutorPreference(requests) {
            if responsibleProcess == .success(getpid()) {
                for permission in permissions where permission.status == .notDetermined {
                    _ = permission.descriptor.request?()
                }
            }
            return permissions.compactMap(\.missing)
        }
        if let aggregated = AggregateError(failures) { throw aggregated }
    }

    package static func changes(of permissions: [Self]) throws(PrivacyError) -> some AsyncSequence<[Self: Status], Never> & Sendable {
        let requested = Set(permissions)
        let tracked = allCases.filter(requested.contains)
        let names = try tracked.map { permission throws(PrivacyError) -> String in try permission.notificationName() }
        let wakes = try Result { () throws(NotifyStatus) in try DarwinNotification.observe(names) }
            .mapError { status in PrivacyError(subject: String(describing: Self.self), reason: .notify(status)) }
            .get()
        let snapshot: @Sendable () -> [Self: Status] = {
            Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status) })
        }
        return chain([snapshot()].async, wakes.map { _ in snapshot() }).removeDuplicates()
    }
}
