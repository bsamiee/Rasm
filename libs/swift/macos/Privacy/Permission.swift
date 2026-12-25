internal import AVFoundation
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import Darwin
internal import Encoding
public import Foundation
internal import Host
internal import IOKit.hidsystem
internal import MacOSSPI
internal import MemberwiseInit
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum Permission: String, CaseIterable, Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted

        fileprivate init(_ access: TCCAccessPreflightResult) {
            self =
                switch access {
                case .granted: .granted
                case .denied: .denied
                case .unknown: .notDetermined
                @unknown default: .notDetermined
                }
        }
    }

    @MemberwiseInit(.public) public struct Denial: Hashable, Sendable {
        public enum Access: Hashable, Sendable {
            case denied(responsible: String?)
            case notDetermined(responsible: String?)
            case restricted
        }

        public let permission: Permission
        public let access: Access

        public var recoverySuggestion: String {
            switch access {
            case .denied(let responsible), .notDetermined(let responsible):
                "Enable \(permission.rawValue) permission for \(responsible ?? "this app") in System Settings (\(permission.settingsURL.absoluteString))."
            case .restricted: "\(permission.rawValue) permission is restricted by policy; inspect System Settings (\(permission.settingsURL.absoluteString))."
            }
        }
    }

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

    private static let responsible = Result { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: getpid()) }

    private static let hid: [IOHIDAccessType: Status] = [kIOHIDAccessTypeGranted: .granted, kIOHIDAccessTypeDenied: .denied]

    private static let prompting = AsyncLock()

    public var settingsURL: URL { URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(traits.anchor)") ?? URL(filePath: "/System/Applications/System Settings.app") }

    public var isRestricted: Bool { traits.service.name.map { key in if #_hasSymbol(TCCAccessRestricted) { TCCAccessRestricted(key) } else { false } } ?? false }

    private var traits: (service: TCCServiceIdentifier, anchor: String, check: (() -> Status?)?, request: (() async -> Bool)?) {
        switch self {
        case .accessibility: (.accessibility, "Privacy_Accessibility", { Self.accessibilityStatus() }, { Self.accessibilityStatus(prompt: true) == .granted })
        case .screenCapture: (.screenCapture, "Privacy_ScreenCapture", { CGPreflightScreenCaptureAccess() ? .granted : nil }, { CGRequestScreenCaptureAccess() })
        case .postEvent: (.postEvent, "Privacy_Accessibility", { Self.hid[IOHIDCheckAccess(kIOHIDRequestTypePostEvent)] }, { IOHIDRequestAccess(kIOHIDRequestTypePostEvent) })
        case .listenEvent: (.listenEvent, "Privacy_ListenEvent", { Self.hid[IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)] }, { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) })
        case .appleEvents: (.appleEvents, "Privacy_Automation", nil, nil)
        case .camera: (.camera, "Privacy_Camera", { Self.captureStatus(.video) }, { await AVCaptureDevice.requestAccess(for: .video) })
        case .microphone: (.microphone, "Privacy_Microphone", { Self.captureStatus(.audio) }, { await AVCaptureDevice.requestAccess(for: .audio) })
        case .pasteboard:
            (
                .pasteboard, "Privacy_Pasteboard",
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
        case .developerTool: (.developerTool, "Privacy_DevTools", nil, nil)
        case .fullDiskAccess: (.systemPolicyAllFiles, "Privacy_AllFiles", nil, nil)
        case .desktopFolder: (.systemPolicyDesktopFolder, "Privacy_FilesAndFolders", nil, nil)
        case .documentsFolder: (.systemPolicyDocumentsFolder, "Privacy_FilesAndFolders", nil, nil)
        case .downloadsFolder: (.systemPolicyDownloadsFolder, "Privacy_FilesAndFolders", nil, nil)
        case .networkVolumes: (.systemPolicyNetworkVolumes, "Privacy_FilesAndFolders", nil, nil)
        case .removableVolumes: (.systemPolicyRemovableVolumes, "Privacy_FilesAndFolders", nil, nil)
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

    // --- [STATUS]

    public func status(for process: audit_token_t? = nil) -> Status {
        let access: Status =
            switch process {
            case let token?:
                traits.service.name.flatMap { key in if #_hasSymbol(TCCAccessPreflightWithAuditToken) { Status(TCCAccessPreflightWithAuditToken(key, token, nil)) } else { nil } } ?? .notDetermined
            case nil: traits.check?() ?? preflight
            }
        return restricting(access)
    }

    public static func accessibilityStatus(prompt: Bool = false) -> Status {
        let everyApplication: [String] = if #available(macOS 27.3, *) { [kAXTrustedCheckTargetAllApplications as String] } else { [] }
        return accessibilityStatus(of: everyApplication, prompt: prompt)
    }

    public static func accessibilityStatus(for application: String, _ others: [String] = [], prompt: Bool = false) -> Status { accessibilityStatus(of: [application] + others, prompt: prompt) }

    private static func accessibilityStatus(of targets: [String], prompt: Bool) -> Status {
        let prompting = unsafe kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        var options: [CFString: Any] = [prompting: prompt]
        if #available(macOS 27.3, *) { options[kAXTrustedCheckOptionTargetBundleIdentifier] = targets }
        return AXIsProcessTrustedWithOptions(options as CFDictionary) ? .granted : accessibility.restricting(accessibility.preflight)
    }

    private var preflight: Status {
        let status = traits.service.name.flatMap { key in if #_hasSymbol(TCCAccessPreflight) { Status(TCCAccessPreflight(key, nil)) } else { nil } } ?? .notDetermined
        return switch status {
        case .granted where self == .accessibility: .denied
        case .granted, .denied, .notDetermined, .restricted: status
        }
    }

    package func restricting(_ status: Status) -> Status { status != .granted && isRestricted ? .restricted : status }

    private var changeNotification: String? {
        switch unsafe (tcc_service_singleton_for_CF_name, tcc_authorization_changed_for_service_notification_name, traits.service.name) {
        case (let lookup?, let read?, let key?):
            unsafe lookup(key).flatMap { service -> String? in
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
            case nil: throw .init(.notificationUnavailable(permission))
            }
        }
        let wakes = try PrivacyError.catching(as: PrivacyError.Reason.host) { () throws(HostError) in try DarwinNotification.deliveries(of: Set(names)) }
        return chain([()].async, wakes).map { _ in Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status()) }) }.removeDuplicates()
    }

    // --- [REQUESTS]

    @concurrent public static func request(_ permissions: [Self]) async -> [PrivacyError] {
        let requested = Set(permissions)
        let ordered = allCases.filter(requested.contains)
        _ = await Result { () async throws(CancellationError) in
            try await prompting.withLock(cancelled: CancellationError()) { () async throws(CancellationError) in
                await (responsible == .success(getpid()) ? ordered : []).async.forEach { permission in
                    _ = await (!Task.isCancelled && permission.status() == .notDetermined ? permission.traits.request : nil)?()
                }
            }
        }
        return ordered.compactMap(\.missing)
    }

    public var missing: PrivacyError? { missing(for: status()) }

    public func missing(for access: Status) -> PrivacyError? {
        let reason: PrivacyError.Reason? =
            switch (access, Self.responsible) {
            case (.granted, _): nil
            case (.restricted, _): .denied(Denial(permission: self, access: .restricted))
            case (.denied, .failure(let error)), (.notDetermined, .failure(let error)): .system(error)
            case (.denied, .success(let responsible)): .denied(Denial(permission: self, access: .denied(responsible: ProcessInstance.name(of: responsible))))
            case (.notDetermined, .success(let responsible)): .denied(Denial(permission: self, access: .notDetermined(responsible: ProcessInstance.name(of: responsible))))
            }
        return reason.map(PrivacyError.init)
    }
}
