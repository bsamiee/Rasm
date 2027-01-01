public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ElementNotification<Reference: Hashable & Sendable>: Sendable {
    public let name: NSAccessibility.Notification
    public let rawValue: AXUIElement
    public let binding: Result<Reference, AccessibilityError>
    public internal(set) var target: Reference
    public let fields: [NSAccessibility.NotificationUserInfoKey: AttributeValue<Reference>]
    public var referenceErrors: [NSAccessibility.NotificationUserInfoKey: [Int: AccessibilityError]] = [:]
    public internal(set) var missed = 0

    public var eventSource: (processID: pid_t, userData: Int64, stateID: Int64)? {
        switch (name, fields[.eventSourceProcessID]?.integer.flatMap(pid_t.init(exactly:)), fields[.eventSourceUserData]?.integer, fields[.eventSourceStateID]?.integer) {
        case (.eventProcessed, let process?, let data?, let state?): (process, Int64(data), Int64(state))
        default: nil
        }
    }

    public var announcement: (text: String, priority: AXPriority?)? {
        switch (name, fields[.announcement]?.string) {
        case (.announcementRequested, let text?): (text, fields[.priority]?.integer.flatMap(AXPriority.init(rawValue:)))
        default: nil
        }
    }

    public func elements(_ field: NSAccessibility.NotificationUserInfoKey) -> [Reference] { fields[field]?.references ?? [] }
}

extension ElementNotification where Reference == Element { public var element: Element { get throws(AccessibilityError) { try binding.get() } } }

extension ElementNotification where Reference == AXElementHandle {
    init(_ element: AXUIElement, name: CFString, info: CFDictionary, target: AXUIElement) {
        let fields = (info as NSDictionary).compactMap { key, value in
            (key as? String).map { (NSAccessibility.NotificationUserInfoKey(rawValue: $0), AttributeValue<AXElementHandle>.decode(value as CFTypeRef) ?? .malformed) }
        }
        self.init(
            name: .init(rawValue: name as String), rawValue: element, binding: .success(AXElementHandle(element)), target: AXElementHandle(target),
            fields: Dictionary(fields, uniquingKeysWith: { _, latest in latest }))
    }

    package var element: AXElementHandle { AXElementHandle(rawValue) }

    func delivered(to source: Element) throws(AccessibilityError) -> ElementNotification<Element> {
        func bind(_ handle: AXElementHandle) -> Result<Element, AccessibilityError> {
            switch handle {
            case target: .success(source)
            case element where name == .uiElementDestroyed: .failure(.notOpen)
            default: Result { () throws(AccessibilityError) in try source.client.bind(handle.element) }
            }
        }
        let references = Set(fields.values.lazy.flatMap(\.references)).union([element])
        let bindings = Dictionary(uniqueKeysWithValues: references.map { ($0, bind($0)) })
        let bound = fields.mapValues { value in value.binding { bindings[$0] } }
        try source.receiver()
        return ElementNotification<Element>(
            name: name, rawValue: rawValue, binding: bindings[element] ?? .failure(.notOpen), target: source, fields: bound.mapValues { $0.value },
            referenceErrors: bound.compactMapValues { $0.failures.isEmpty ? nil : $0.failures }, missed: missed)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    public static let eventTimestamp = ax_event_timestamp_key()
    public static let mainThreadIdleUntil = ax_main_thread_idle_until_key()
    public static let remoteApplicationElements = ax_remote_application_elements_key()
    public static let uiElementTitle = Self(rawValue: kAXUIElementTitleKey)
}
