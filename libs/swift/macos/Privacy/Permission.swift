internal import AVFoundation
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import CoreServices.AE
public import Darwin
internal import Encoding
public import Foundation
internal import Host
internal import IOKit.hidsystem
internal import MacOSSPI
internal import Processes
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

public enum Permission: String, CaseIterable, Hashable, Sendable {
    // --- [TYPES]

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

    public struct Denial: Hashable, Sendable {
        public enum Access: Hashable, Sendable {
            case denied(responsible: String?)
            case notDetermined(responsible: String?)
            case restricted
        }

        public let permission: Permission
        public let access: Access

        public init(permission: Permission, access: Access) {
            (self.permission, self.access) = (permission, access)
        }

        public var recoverySuggestion: String {
            switch access {
            case .denied(let responsible), .notDetermined(let responsible):
                "Enable \(permission.rawValue) permission for \(responsible ?? "this app") in System Settings (\(permission.settingsURL.absoluteString))."
            case .restricted:
                "\(permission.rawValue) permission is restricted by policy; inspect System Settings (\(permission.settingsURL.absoluteString))."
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

    private static let hid: [IOHIDAccessType: Status] = [kIOHIDAccessTypeGranted: .granted, kIOHIDAccessTypeDenied: .denied]

    private static let automation: [OSStatus: Status] = [
        noErr: .granted,
        OSStatus(errAEEventNotPermitted): .denied,
        OSStatus(errAEEventWouldRequireUserConsent): .notDetermined,
    ]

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
                },
                nil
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

    private var preflight: Status {
        let status = traits.service.name.flatMap { key in if #_hasSymbol(TCCAccessPreflight) { Status(TCCAccessPreflight(key, nil)) } else { nil } } ?? .notDetermined
        return switch status {
        case .granted where self == .accessibility: .denied
        case .granted, .denied, .notDetermined, .restricted: status
        }
    }

    private func restricting(_ status: Status) -> Status { status != .granted && isRestricted ? .restricted : status }

    public var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(traits.anchor)") ?? URL(filePath: "/System/Applications/System Settings.app")
    }

    public var isRestricted: Bool {
        traits.service.name.map { key in if #_hasSymbol(TCCAccessRestricted) { TCCAccessRestricted(key) } else { false } } ?? false
    }

    public func status(for process: audit_token_t? = nil) -> Status {
        let access: Status =
            switch process {
            case let token?:
                traits.service.name.flatMap { key in
                    if #_hasSymbol(TCCAccessPreflightWithAuditToken) { Status(TCCAccessPreflightWithAuditToken(key, token, nil)) } else { nil }
                } ?? .notDetermined
            case nil: traits.check?() ?? preflight
            }
        return restricting(access)
    }

    public static func accessibilityStatus(for bundleIdentifier: String? = nil, prompt: Bool = false) -> Status {
        let promptKey = unsafe kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        let options: [CFString: Any] =
            if #available(macOS 27.3, *) {
                [promptKey: prompt, kAXTrustedCheckOptionTargetBundleIdentifier: bundleIdentifier as CFString? ?? kAXTrustedCheckTargetAllApplications]
            } else {
                [promptKey: prompt]
            }
        return AXIsProcessTrustedWithOptions(options as CFDictionary) ? .granted : accessibility.restricting(accessibility.preflight)
    }

    public static func appleEventsStatus(
        of target: NSAppleEventDescriptor,
        eventClass: AEEventClass = AEEventClass(typeWildCard),
        eventID: AEEventID = AEEventID(typeWildCard),
        prompt: Bool = false
    ) -> Status {
        appleEvents.restricting(automation[unsafe AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, prompt)] ?? appleEvents.preflight)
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

    // --- [REQUESTS]

    private static let requests = TurnQueue<ObjectIdentifier>()

    @concurrent public static func request(_ permissions: [Self]) async -> [PrivacyError] {
        let requested = Set(permissions)
        let ordered = allCases.filter(requested.contains)
        _ = await Result { () async throws(CancellationError) in
            try await requests.perform(for: ObjectIdentifier(Self.self), cancelled: CancellationError()) { () async throws(CancellationError) in
                await (responsible == .success(getpid()) ? ordered : []).async.forEach { permission in
                    _ = await (!Task.isCancelled && permission.status() == .notDetermined ? permission.traits.request : nil)?()
                }
            }
        }
        return ordered.compactMap(\.missing)
    }

    public static func changes(of permissions: [Self]) throws(PrivacyError) -> some AsyncSequence<[Self: Status], Never> & Sendable {
        let requested = Set(permissions)
        let tracked = allCases.filter(requested.contains)
        let names = try tracked.map { permission throws(PrivacyError) -> String in
            let name: String? = permission.traits.service.name.flatMap { key in
                switch unsafe (tcc_service_singleton_for_CF_name, tcc_authorization_changed_for_service_notification_name) {
                case (let lookup?, let notification?):
                    unsafe lookup(key).flatMap { service in
                        switch Int(unsafe notification(service, nil, 0)) {
                        case let length where length > 0:
                            withUnsafeTemporaryAllocation(of: CChar.self, capacity: length + 1) { bytes in
                                unsafe bytes.initialize(repeating: 0)
                                let written = unsafe notification(service, bytes.baseAddress, bytes.count)
                                return written == length ? unsafe bytes.baseAddress.flatMap { base in unsafe String(validatingCString: base) } : nil
                            }
                        default: nil
                        }
                    }
                case (nil, _), (_, nil): nil
                }
            }
            return switch name {
            case let name? where !name.isEmpty: name
            case .some, nil: throw .init(.notificationUnavailable(permission))
            }
        }
        let wakes = try PrivacyError.catching(as: PrivacyError.Reason.host) { () throws(HostError) in try DarwinNotification.observe(names) }
        return chain([()].async, wakes)
            .map { _ in Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status()) }) }
            .removeDuplicates()
    }
}
