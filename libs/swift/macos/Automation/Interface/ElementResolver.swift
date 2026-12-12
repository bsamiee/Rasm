internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Processes
internal import System
internal import Tagged
internal import Trust
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    // --- [IDENTITY]

    var isRemoteWebContent: Bool { actualProcess != process }

    func drawingWindow(using rows: [WindowRecord]) -> CGWindowID? {
        drawingWindowID.map { number in
            let remote: (answering: pid_t, process: pid_t)? =
                switch (actualProcess, process) {
                case let (answering?, process?) where answering != process: (answering, process)
                case (.some, .some), (nil, _), (_, nil): nil
                }
            let twin: WindowRecord? = remote.flatMap { (remote: (answering: pid_t, process: pid_t)) -> WindowRecord? in
                rows.first { row in row.id == number && row.title != nil }.flatMap { (drawing: WindowRecord) -> WindowRecord? in
                    let twins: [CGWindowID: WindowRecord] = rows.filter { row in row.bounds == drawing.bounds && row.title == drawing.title }.keyed(by: \.id)
                    return twins.count == 2 && twins[number]?.ownerPID == remote.answering ? twins.values.first { row in row.id != number } : nil
                }.flatMap { (twin: WindowRecord) -> WindowRecord? in
                    let served: pid_t = Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: remote.answering) })[case: \.success] ?? remote.process
                    return twin.ownerPID != remote.answering && twin.ownerPID == served ? twin : nil
                }
            }
            return twin?.id ?? number
        }
    }

    // --- [READS]

    func element() throws(DomainError<AutomationReason>) -> (element: AccessibilityElement, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let read = element(0) { handle in
            handles.append(handle)
            return AccessibilityElement.ID(rawValue: handles.count - 1)
        }
        return (try answered(read.answer, read.element, reading: "element") ?? read.element, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> AttributeValue? {
        let read: (answer: AXError, value: AttributeValue?) = value(attribute)
        return try answered(read.answer, read.value, reading: attribute.rawValue)
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let read = rawAttribute(attribute)
        return Self.listed(try answered(read.answer, read.value, reading: attribute.rawValue))
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        var values: CFArray?
        let counted = valueCount(attribute)
        let shown: CFIndex = try answered(counted.answer, counted.count, reading: attribute.rawValue) ?? 0
        let answer: AXError = unsafe window.lowerBound < shown ? AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, window.lowerBound, window.count, &values) : .noValue
        return Self.listed(try answered(answer, values, reading: attribute.rawValue))
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let predicate: [String: Any?] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32.max, kAXVisibleOnlyKey: visibleOnly, NSAccessibilitySearchTextKey: text
        ]
        return Self.listed(try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate.compactMapValues(\.self) as CFDictionary))
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? {
        let read = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(read.answer, read.value, reading: attribute.rawValue)
    }

    func readParameterizedAttributes() throws(DomainError<AutomationReason>) -> Set<NSAccessibility.ParameterizedAttribute> {
        let read = parameterizedAttributes()
        return try answered(read.answer, read.attributes, reading: "parameterized attributes") ?? []
    }

    func offers(_ action: NSAccessibility.Action) throws(DomainError<AutomationReason>) -> Bool {
        let read = actions()
        return try answered(read.answer, read.actions, reading: "actions")?.contains(action) == true
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> Bool {
        let status = isSettable(attribute)
        return switch status.answer {
        case .success: status.settable
        case .noValue, .attributeUnsupported: false
        case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    // --- [TEXT]

    func runs(of read: AccessibilityElement, interning intern: (AXUIElement) -> AccessibilityElement.ID) throws(DomainError<AutomationReason>) -> [Control.Run] {
        let offered: Set<NSAccessibility.ParameterizedAttribute> = try read.subrole == .secureTextField ? [] : readParameterizedAttributes()
        let visible: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { range in
            range.length > 0 && offered.contains(.attributedStringForRange) ? CFRange(location: range.location, length: range.length) : nil
        }
        let source: (start: Int, styled: CFTypeRef?, indexed: Set<NSAccessibility.ParameterizedAttribute>) =
            switch visible {
            case let range?:
                (
                    range.location, try AXValue.encode(range).flatMap { (span: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) },
                    offered
                )
            case nil:
                (
                    0,
                    try (offered.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange]) ? parameterized(.textMarkerRangeForUIElement, self) : nil).flatMap {
                        (whole: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.attributedStringForTextMarkerRange, whole)
                    }, []
                )
            }
        let styled: NSAttributedString? = (source.styled as? NSAttributedString).flatMap { styled in styled.length > 0 ? styled : nil }
        return try styled.map { (styled: NSAttributedString) throws(DomainError<AutomationReason>) -> [Control.Run] in
            let ends: [Int] = source.indexed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [source.start, source.start + styled.length - 1] : []
            let lines: [Int?] = try ends.map { (index: Int) throws(DomainError<AutomationReason>) -> Int? in
                try parameterized(.lineForIndex, index as NSNumber).flatMap { raw in (raw as? NSNumber)?.intValue }.flatMap { line in line == NSNotFound ? nil : line }
            }
            let following: [Int] = lines.adjacentPairs().flatMap { (first: Int?, last: Int?) -> [Int] in
                first.flatMap { first in last.map { last in Array(stride(from: first + 1, through: last, by: 1)) } } ?? []
            }
            let breaks: [Int] = try following.map { (line: Int) throws(DomainError<AutomationReason>) -> Int? in
                try parameterized(.rangeForLine, line as NSNumber).flatMap { value in AttributeValue.decode(value)?.range.map { range in range.location - source.start } }
            }.compactMap(\.self)
            let segments = sequence(state: 0) { (next: inout Int) -> (range: NSRange, attributes: [NSAttributedString.Key: Any])? in
                (next < styled.length ? next : nil).map { index in
                    var effective = NSRange()
                    let attributes = unsafe styled.attributes(at: index, effectiveRange: &effective)
                    next = NSMaxRange(effective)
                    return (effective, attributes)
                }
            }
            let pieces: [(range: NSRange, attributes: [String: AttributeValue])] = segments.flatMap { segment in
                let attributes: [String: AttributeValue] = Dictionary(
                    uniqueKeysWithValues: segment.attributes.compactMap { key, value in AttributeValue.decode(value as CFTypeRef, interning: intern).map { decoded in (key.rawValue, decoded) } })
                let cuts: [Int] = [segment.range.location] + breaks.filter { cut in segment.range.location < cut && cut < NSMaxRange(segment.range) } + [NSMaxRange(segment.range)]
                return cuts.adjacentPairs().map { lower, upper in (range: NSRange(location: lower, length: upper - lower), attributes: attributes) }
            }
            return try pieces.map { piece throws(DomainError<AutomationReason>) -> Control.Run in
                let bounds = CFRange(location: source.start + piece.range.location, length: piece.range.length)
                let boxed: AXValue? = source.indexed.contains(.boundsForRange) ? AXValue.encode(bounds) : nil
                let frame: CGRect? = try boxed.flatMap { (boxed: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) }.flatMap { value in
                    AttributeValue.decode(value)?.rect
                }
                return Control.Run(
                    range: Control.TextRange(location: bounds.location, length: bounds.length), text: styled.attributedSubstring(from: piece.range).string, attributes: piece.attributes,
                    frame: frame.flatMap { rect in rect.isEmpty ? nil : rect })
            }
        } ?? []
    }

    // --- [WRITES]

    func scroll(to goal: Double) throws(DomainError<AutomationReason>) -> Double? {
        switch writeAttribute(.value, value: goal as NSNumber) {
        case .success: try value(.value)?.number
        case let answer: throw .init(answer, subject: "scroll bar of \(diagnosticName)", process: process, call: .action)
        }
    }

    // --- [FAILURES]

    func failure(_ error: AXError, reading attribute: String) -> DomainError<AutomationReason> {
        DomainError<AutomationReason>(error, subject: process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute, process: process) { status in
            DomainError<AutomationReason>(subject: "\(attribute) of \(diagnosticName)", reason: .accessibility(status))
        }
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(DomainError<AutomationReason>) -> Value? {
        switch answer {
        case .success: value
        case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
        case .failure, .illegalArgument, .invalidUIElement, .invalidUIElementObserver, .attributeUnsupported, .actionUnsupported, .notificationUnsupported, .notImplemented,
            .notificationAlreadyRegistered, .notificationNotRegistered, .noValue, .parameterizedAttributeUnsupported, .notEnoughPrecision:
            nil
        @unknown default: nil
        }
    }

    private static func listed(_ payload: CFTypeRef?) -> [AXUIElement] {
        (payload as? [AnyObject]).map { items in items.compactMap(Self.decode) } ?? payload.flatMap(Self.decode).map { element in [element] } ?? []
    }
}
