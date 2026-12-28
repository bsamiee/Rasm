public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
@unsafe @preconcurrency import CoreFoundation
import Foundation
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ElementNotification<Reference: Hashable & Sendable>: Sendable {
    public let name: NSAccessibility.Notification
    public let rawValue: AXUIElement
    public let binding: Result<Reference, AccessibilityError>
    public let target: Reference
    public let fields: [NSAccessibility.NotificationUserInfoKey: AttributeValue<Reference>]

    public func elements(_ field: NSAccessibility.NotificationUserInfoKey) -> [Reference] { fields[field]?.references ?? [] }
}

extension ElementNotification where Reference == Element { public var element: Element { get throws(AccessibilityError) { try binding.get() } } }

extension ElementNotification where Reference == AXElementHandle {
    package var element: AXElementHandle { AXElementHandle(rawValue) }

    init(_ element: AXUIElement, name: CFString, info: CFDictionary, target: AXUIElement) {
        let fields = (info as NSDictionary).compactMap { key, value in
            (key as? String).map { (NSAccessibility.NotificationUserInfoKey(rawValue: $0), AttributeValue<AXElementHandle>.decode(value as CFTypeRef) ?? .malformed) }
        }
        self.init(
            name: .init(rawValue: name as String), rawValue: element, binding: .success(AXElementHandle(element)), target: AXElementHandle(target),
            fields: Dictionary(fields, uniquingKeysWith: { _, latest in latest }))
    }

    func delivered(to source: Element) throws(AccessibilityError) -> ElementNotification<Element> {
        let binding = Result { () throws(AccessibilityError) -> Element in
            switch element {
            case target: source
            default: try source.client.bind(rawValue)
            }
        }
        func bind(_ handle: AXElementHandle) -> Element? {
            switch handle {
            case target: source
            case element: try? binding.get()
            default: try? source.client.bind(handle.element)
            }
        }
        let boundFields = fields.mapValues { $0.resolving(bind) }
        _ = try source.receiver()
        return ElementNotification<Element>(name: name, rawValue: rawValue, binding: binding, target: source, fields: boundFields)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXError {
    public var isRegistrationAccepted: Bool { self == .success || self == .notificationAlreadyRegistered }

    package var confirmsNotificationRemoval: Bool { self == .success || self == .notificationNotRegistered }
}

extension NSAccessibility.Notification {
    public static let activeElementChanged = Self(rawValue: kAXActiveElementChangedNotification)
    public static let currentStateChanged = Self(rawValue: kAXCurrentStateChangedNotification)
    public static let elementBusyChanged = Self(rawValue: kAXElementBusyChangedNotification)
    public static let eventProcessed = ax_event_processed_notification()
    public static let expandedChanged = Self(rawValue: kAXExpandedChangedNotification)
    public static let focusedTabChanged = ax_focused_tab_changed_notification()
    public static let invalidStatusChanged = Self(rawValue: kAXInvalidStatusChangedNotification)
    public static let layoutComplete = Self(rawValue: kAXLayoutCompleteNotification)
    public static let liveRegionChanged = Self(rawValue: kAXLiveRegionChangedNotification)
    public static let liveRegionCreated = Self(rawValue: kAXLiveRegionCreatedNotification)
    public static let loadComplete = Self(rawValue: kAXLoadCompleteNotification)
    public static let mainThreadIdle = ax_main_thread_idle_notification()
    public static let menuClosed = Self(rawValue: kAXMenuClosedNotification)
    public static let menuItemSelected = Self(rawValue: kAXMenuItemSelectedNotification)
    public static let menuOpened = Self(rawValue: kAXMenuOpenedNotification)
    public static let remoteApplicationElementsAdded = ax_remote_elements_added_notification()
    public static let remoteApplicationElementsRemoved = ax_remote_elements_removed_notification()
}

extension NSAccessibility.NotificationUserInfoKey {
    public static let eventSourceProcessID = ax_event_source_process_id_key()
    public static let eventSourceStateID = ax_event_source_state_id_key()
    public static let eventSourceUserData = ax_event_source_user_data_key()
    public static let remoteApplicationElements = ax_remote_application_elements_key()
    public static let uiElementTitle = Self(rawValue: kAXUIElementTitleKey)
}
