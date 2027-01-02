public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
public import Foundation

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
        let process = fields[.eventSourceProcessID]?.whole(as: pid_t.self)
        return switch (name, process, fields[.eventSourceUserData]?.whole(as: Int64.self), fields[.eventSourceStateID]?.whole(as: Int64.self)) {
        case (.eventProcessed, let process?, let data?, let state?): (process, data, state)
        case _: nil
        }
    }

    public var priority: NSAccessibilityPriorityLevel? { fields[.priority]?.whole().flatMap(NSAccessibilityPriorityLevel.init(rawValue:)) }
    public var announcement: (text: String, priority: NSAccessibilityPriorityLevel?)? { name == .announcementRequested ? fields[.announcement]?.string.map { ($0, priority) } : nil }
    public var remoteApplicationElements: [Reference]? { fields[.remoteApplicationElements]?.references }
    public var title: String? { fields[.uiElementTitle]?.string }
    public var eventTimestamp: TimeInterval? { fields[.eventTimestamp]?.number }
    public var mainThreadIdleUntil: TimeInterval? { fields[.mainThreadIdleUntil]?.number }
    public var textStateChangeType: Int? { fields[.textStateChangeType]?.whole() }
    public var textStateSync: Bool? { fields[.textStateSync]?.flag }

    public func elements(_ field: NSAccessibility.NotificationUserInfoKey = .uiElements) -> [Reference] { fields[field]?.references ?? [] }
}

extension ElementNotification where Reference == Element { public var element: Element { get throws(AccessibilityError) { try binding.get() } } }

extension ElementNotification where Reference == AXElementHandle {
    init(_ element: AXUIElement, name: CFString, info: CFDictionary, target: AXUIElement) {
        let fields = (info as? [String: AnyObject] ?? [:]).map { key, value in (NSAccessibility.NotificationUserInfoKey(rawValue: key), AttributeValue<AXElementHandle>.decode(value) ?? .malformed) }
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
            default: Result { () throws(AccessibilityError) in try source.bind(handle.element) }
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
