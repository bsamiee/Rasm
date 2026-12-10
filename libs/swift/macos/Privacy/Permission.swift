@unsafe @preconcurrency import ApplicationServices.HIServices
import AsyncAlgorithms
import CoreGraphics
import Darwin
import Dispatch
package import Errors
package import Foundation
import Host
import IOKit.hidsystem
internal import PrivateSPI.TCC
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
            service: TCCService,
            anchor: String,
            publicStatus: (@Sendable () -> Bool?)?,
            request: (@Sendable () -> Bool)?,
        )
    {
        switch self {
            case .accessibility:
                (
                    .accessibility,
                    "Privacy_Accessibility",
                    { AXIsProcessTrusted() ? true : nil },
                    { unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                )
            case .screenCapture:
                (
                    .screenCapture,
                    "Privacy_ScreenCapture",
                    { CGPreflightScreenCaptureAccess() ? true : nil },
                    CGRequestScreenCaptureAccess,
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
            case .appleEvents: (.appleEvents, "Privacy_Automation", nil, nil)
            case .camera: (.camera, "Privacy_Camera", nil, nil)
            case .microphone: (.microphone, "Privacy_Microphone", nil, nil)
            case .pasteboard: (.pasteboard, "Privacy_Pasteboard", nil, nil)
            case .developerTool: (.developerTool, "Privacy_DevTools", nil, nil)
            case .fullDiskAccess: (.allFiles, "Privacy_AllFiles", nil, nil)
            case .desktopFolder: (.desktopFolder, "Privacy_FilesAndFolders", nil, nil)
            case .documentsFolder: (.documentsFolder, "Privacy_FilesAndFolders", nil, nil)
            case .downloadsFolder: (.downloadsFolder, "Privacy_FilesAndFolders", nil, nil)
            case .networkVolumes: (.networkVolumes, "Privacy_FilesAndFolders", nil, nil)
            case .removableVolumes: (.removableVolumes, "Privacy_FilesAndFolders", nil, nil)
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
        rasm_tcc_restricted_check(descriptor.service)
    }

    package var status: Status {
        let current = descriptor
        if let outcome = current.publicStatus?() {
            return outcome ? .granted : (isRestricted ? .restricted : .denied)
        }
        let restricted = isRestricted
        let resolved = Status(rasm_tcc_preflight_check(current.service), restricted: restricted)
        return switch (self, resolved) {
            case (.accessibility, .granted): restricted ? .restricted : .denied
            case (_, let resolved): resolved
        }
    }

    package func status(for auditToken: audit_token_t) -> Status {
        Status(rasm_tcc_audit_token_preflight_check(descriptor.service, auditToken), restricted: isRestricted)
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
        guard let name = rasm_tcc_service_notification_name_copy(descriptor.service) as String?, !name.isEmpty else {
            throw PrivacyError(subject: rawValue, reason: .notificationUnavailable)
        }
        return name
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
        let wakes = try observeNotifications(names)
        let snapshot: @Sendable () -> [Self: Status] = {
            Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status) })
        }
        return chain([snapshot()].async, wakes.map { _ in snapshot() }).removeDuplicates()
    }

    private static func observeNotifications(_ names: [String]) throws(PrivacyError) -> AsyncStream<Void> {
        do throws(NotifyStatus) {
            return try DarwinNotification.observe(names)
        } catch {
            throw PrivacyError(subject: String(describing: Self.self), reason: .notify(error))
        }
    }
}
