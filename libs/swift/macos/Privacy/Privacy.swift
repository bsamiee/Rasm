@unsafe @preconcurrency import ApplicationServices
package import CasePaths
import Concurrency
import CoreGraphics
import Darwin
import Dispatch
package import Encoding
package import Foundation
import IOKit.hidsystem
import Processes
import SPI.TCC
import Synchronization
package import System

// --- [MODELS] --------------------------------------------------------------------------

package enum Permission: CaseIterable, Sendable {
    // --- [ACCESS]

    case accessibility
    case screenCapture
    case postEvent
    case listenEvent

    private static let responsible: Result<pid_t, Errno> = Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: getpid()) })

    private static let settings: URL = {
        guard let settings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") else { preconditionFailure("Privacy & Security settings URL is malformed") }
        return settings
    }()

    private static let authorizations: Mutex<(generation: UInt64, known: [Self: IOHIDAccessType]?)> = Mutex((generation: 0, known: watch()))

    private var host: (service: CFString, request: () -> Bool, anchor: String) {
        switch self {
            case .accessibility:
                (
                    kTCCServiceAccessibility,
                    { () -> Bool in unsafe AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) },
                    "Privacy_Accessibility",
                )
            case .screenCapture: (kTCCServiceScreenCapture, CGRequestScreenCaptureAccess, "Privacy_ScreenCapture")
            case .postEvent: (kTCCServicePostEvent, { () -> Bool in IOHIDRequestAccess(kIOHIDRequestTypePostEvent) }, "Privacy_Accessibility")
            case .listenEvent: (kTCCServiceListenEvent, { () -> Bool in IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }, "Privacy_ListenEvent")
        }
    }

    private var access: IOHIDAccessType {
        let (generation, known): (UInt64, IOHIDAccessType?) = Self.authorizations.withLock { state in (state.generation, state.known?[self]) }
        if let known { return known }
        let read: IOHIDAccessType = TCCAccessPreflight(host.service, nil)
        Self.authorizations.withLock { state in
            if state.generation == generation { state.known?[self] = read }
        }
        return read
    }

    package var missing: PrivacyFailure? {
        let state: IOHIDAccessType = access
        guard state != kIOHIDAccessTypeGranted else { return nil }
        let settings: URL = Self.settings.appending(queryItems: [URLQueryItem(name: host.anchor, value: nil)])
        let reason: PrivacyFailure.Reason =
            switch (state, Self.responsible.map(ProcessInstance.name(of:))) {
                case (_, .failure(let error)): .system(error)
                case (kIOHIDAccessTypeDenied, .success(let responsible)): .denied(responsible: responsible, settings: settings)
                case (_, .success(let responsible)): .unknown(responsible: responsible, settings: settings)
            }
        return PrivacyFailure(subject: String(describing: self), reason: reason)
    }

    private static func watch() -> [Self: IOHIDAccessType]? {
        let services: [OpaquePointer] = unsafe allCases.compactMap { (permission: Self) -> OpaquePointer? in unsafe tcc_service_singleton_for_CF_name(permission.host.service) }
        let names: [String] = unsafe services.map { (service: OpaquePointer) -> String in
            let length = Int(unsafe tcc_authorization_changed_for_service_notification_name(service, nil, 0))
            return unsafe String(unsafeUninitializedCapacity: length + 1) { (buffer: UnsafeMutableBufferPointer<UInt8>) -> Int in
                unsafe buffer.withMemoryRebound(to: CChar.self) { (characters: UnsafeMutableBufferPointer<CChar>) -> Int in
                    Int(unsafe tcc_authorization_changed_for_service_notification_name(service, characters.baseAddress, characters.count))
                }
            }
        }
        let wakes: [AsyncStream<Void>] = names.compactMap { (name: String) -> AsyncStream<Void>? in try? DarwinNotification(name: name).notifications() }
        for wake in wakes {
            Task { for await _ in wake { Self.invalidate() } }
        }
        return wakes.count == allCases.count ? [:] : nil
    }

    private static func invalidate() {
        authorizations.withLock { state in
            state.generation &+= 1
            state.known?.removeAll()
        }
    }

    // --- [REQUESTS]

    private static let requests = DispatchSerialQueue(label: String(reflecting: Self.self))

    @concurrent
    package static func request(_ permissions: [Self]) async throws(AggregateError<PrivacyFailure>) {
        let failures: [PrivacyFailure] = await withTaskExecutorPreference(requests) { () -> [PrivacyFailure] in
            for permission in permissions where responsible == .success(getpid()) && permission.missing?.reason.is(\.unknown) == true {
                _ = permission.host.request()
            }
            invalidate()
            return permissions.compactMap(\.missing)
        }
        if let aggregated = AggregateError(failures) { throw aggregated }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct PrivacyFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case denied(responsible: String?, settings: URL)
        case unknown(responsible: String?, settings: URL)
        case system(Errno)
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .denied, .unknown: [:]
            case .system(let error): [NSUnderlyingErrorKey: error]
        }
    }
}
