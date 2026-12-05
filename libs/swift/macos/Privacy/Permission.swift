@unsafe @preconcurrency import ApplicationServices
import CoreGraphics
import Darwin
import Dispatch
package import Encoding
package import Foundation
import Host
import IOKit.hidsystem
import Processes
import SPI.TCC
import Synchronization
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum Permission: String, CaseIterable, Hashable, Sendable {
    // --- [TYPES]

    package enum Status: Equatable, Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case restricted

        init(_ access: IOHIDAccessType, restricted: Bool) {
            self =
                switch access {
                    case kIOHIDAccessTypeGranted: .granted
                    case kIOHIDAccessTypeDenied: restricted ? .restricted : .denied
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

    package static let responsibleProcess: Result<pid_t, Errno> = Result { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: getpid()) }

    private static let settingsBase: URL = {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") else {
            preconditionFailure("Privacy & Security settings URL is malformed")
        }
        return settings
    }()

    private static let cache: Mutex<(generation: UInt64, values: [Self: IOHIDAccessType], watched: Set<Self>, watching: Set<Self>)> = Mutex((0, [:], [], []))

    private var descriptor: (service: CFString, anchor: String, request: (@Sendable () -> Bool)?) {
        switch self {
            case .accessibility:
                (
                    kTCCServiceAccessibility,
                    "Privacy_Accessibility",
                    { unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                )
            case .screenCapture: (kTCCServiceScreenCapture, "Privacy_ScreenCapture", CGRequestScreenCaptureAccess)
            case .postEvent: (kTCCServicePostEvent, "Privacy_Accessibility", { IOHIDRequestAccess(kIOHIDRequestTypePostEvent) })
            case .listenEvent: (kTCCServiceListenEvent, "Privacy_ListenEvent", { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) })
            case .appleEvents: (kTCCServiceAppleEvents, "Privacy_Automation", nil)
            case .camera: (kTCCServiceCamera, "Privacy_Camera", nil)
            case .microphone: (kTCCServiceMicrophone, "Privacy_Microphone", nil)
            case .pasteboard: (kTCCServicePasteboard, "Privacy_Pasteboard", nil)
            case .developerTool: (kTCCServiceDeveloperTool, "Privacy_DevTools", nil)
            case .fullDiskAccess: (kTCCServiceSystemPolicyAllFiles, "Privacy_AllFiles", nil)
            case .desktopFolder: (kTCCServiceSystemPolicyDesktopFolder, "Privacy_FilesAndFolders", nil)
            case .documentsFolder: (kTCCServiceSystemPolicyDocumentsFolder, "Privacy_FilesAndFolders", nil)
            case .downloadsFolder: (kTCCServiceSystemPolicyDownloadsFolder, "Privacy_FilesAndFolders", nil)
            case .networkVolumes: (kTCCServiceSystemPolicyNetworkVolumes, "Privacy_FilesAndFolders", nil)
            case .removableVolumes: (kTCCServiceSystemPolicyRemovableVolumes, "Privacy_FilesAndFolders", nil)
        }
    }

    package var settingsURL: URL {
        Self.settingsBase.appending(queryItems: [URLQueryItem(name: descriptor.anchor, value: nil)])
    }

    package var isRestricted: Bool {
        TCCAccessRestricted(descriptor.service)
    }

    package var status: Status {
        Status(preflight(), restricted: isRestricted)
    }

    package func status(for auditToken: audit_token_t) -> Status {
        Status(TCCAccessPreflightWithAuditToken(descriptor.service, auditToken, nil), restricted: isRestricted)
    }

    package var missing: PrivacyFailure? {
        let current = status
        switch current {
            case .granted:
                return nil
            case .restricted:
                return PrivacyFailure(subject: rawValue, reason: .restricted(settings: settingsURL))
            case .denied, .notDetermined:
                let url = settingsURL
                let reason: PrivacyFailure.Reason =
                    switch Self.responsibleProcess.map(ProcessInstance.name(of:)) {
                        case .failure(let error): .system(error)
                        case .success(let responsible): current == .denied ? .denied(responsible: responsible, settings: url) : .unknown(responsible: responsible, settings: url)
                    }
                return PrivacyFailure(subject: rawValue, reason: reason)
        }
    }

    private var notificationName: String? {
        guard let service = unsafe tcc_service_singleton_for_CF_name(descriptor.service) else { return nil }
        let length = Int(unsafe tcc_authorization_changed_for_service_notification_name(service, nil, 0))
        guard length > 0 else { return nil }
        return String(unsafeUninitializedCapacity: length + 1) { buffer in
            unsafe buffer.withMemoryRebound(to: CChar.self) { characters in
                let written = Int(unsafe tcc_authorization_changed_for_service_notification_name(service, characters.baseAddress, characters.count))
                return max(0, min(written, length))
            }
        }
    }

    private func preflight() -> IOHIDAccessType {
        let (generation, known, alreadyWatched) = Self.cache.withLock { state in (state.generation, state.values[self], state.watched.contains(self)) }
        if let known { return known }
        let watched = alreadyWatched || Self.watch(self)
        let state = TCCAccessPreflight(descriptor.service, nil)
        if watched {
            Self.cache.withLock { held in
                if held.generation == generation { held.values[self] = state }
            }
        }
        return state
    }

    private static func watch(_ permission: Self) -> Bool {
        guard let name = permission.notificationName else { return false }
        let claimed = cache.withLock { state -> Bool in
            guard !state.watched.contains(permission) else { return false }
            return state.watching.insert(permission).inserted
        }
        guard claimed else { return cache.withLock { state in state.watched.contains(permission) } }
        guard let wake = try? DarwinNotification(name: name).notifications() else {
            cache.withLock { state in _ = state.watching.remove(permission) }
            return false
        }
        cache.withLock { state in
            state.watching.remove(permission)
            state.watched.insert(permission)
        }
        Task { for await _ in wake { Self.invalidate([permission]) } }
        return true
    }

    private static func invalidate(_ permissions: [Self]? = nil) {
        cache.withLock { state in
            state.generation &+= 1
            if let permissions {
                for permission in permissions { state.values[permission] = nil }
            } else {
                state.values.removeAll()
            }
        }
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent
    package static func request(_ permissions: [Self]) async throws(AggregateError<PrivacyFailure>) {
        let failures: [PrivacyFailure] = await withTaskExecutorPreference(requests) {
            for permission in permissions where responsibleProcess == .success(getpid()) && permission.status == .notDetermined {
                _ = permission.descriptor.request?()
            }
            invalidate()
            return permissions.compactMap(\.missing)
        }
        if let aggregated = AggregateError(failures) { throw aggregated }
    }

    package static func changes(of permissions: [Self]) throws(PrivacyFailure) -> AsyncStream<[Self: Status]> {
        let tracked = Array(Set(permissions))
        let names = Array(Set(tracked.compactMap(\.notificationName)))
        let wakes: AsyncStream<Void>?
        if names.isEmpty {
            wakes = nil
        } else {
            do throws(DarwinNotification.Failure) {
                wakes = try DarwinNotification.observe(names)
            } catch {
                throw PrivacyFailure(subject: String(describing: Self.self), reason: .notify(error))
            }
        }
        let (stream, continuation) = AsyncStream<[Self: Status]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let snapshot: @Sendable () -> [Self: Status] = {
            Dictionary(uniqueKeysWithValues: tracked.map { permission in (permission, permission.status) })
        }
        Self.invalidate(tracked)
        let initial = snapshot()
        continuation.yield(initial)
        guard let wakes else {
            continuation.finish()
            return stream
        }
        let task = Task {
            var last = initial
            for await _ in wakes {
                Self.invalidate(tracked)
                let current = snapshot()
                if current != last {
                    last = current
                    continuation.yield(current)
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
