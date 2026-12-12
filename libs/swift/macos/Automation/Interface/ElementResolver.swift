internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Processes
internal import System
internal import Tagged
internal import Applications
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    // --- [IDENTITY]

    var isRemoteWebContent: Bool { actualProcess.map { answering in answering != process } ?? false }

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
        let page = window.clamped(to: 0..<max(0, shown))
        let answer: AXError = unsafe page.isEmpty ? .noValue : AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, page.lowerBound, page.count, &values)
        return Self.listed(try answered(answer, values, reading: attribute.rawValue))
    }

    func nativeSearch(_ keys: [NSAccessibilitySearchKey], limit: Int, containing text: String? = nil, visibleOnly: Bool = false) -> (answer: AXError, elements: [AXUIElement]) {
        let selector = NSAccessibility.ParameterizedAttribute.uiElementsForSearchPredicateParameterizedAttribute
        let offered = parameterizedAttributes()
        switch (offered.answer, offered.attributes.contains(selector), limit > 0) {
        case (.success, true, true):
            let predicate: [String: Any?] = [
                NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32(clamping: limit), NSAccessibilitySearchCurrentElementKey: self,
                NSAccessibilitySearchDirectionKey: NSAccessibilitySearchDirectionNext, kAXVisibleOnlyKey: visibleOnly ? true : nil, NSAccessibilitySearchTextKey: text
            ]
            let read: (answer: AXError, value: CFTypeRef?) = parameterized(selector, predicate.compactMapValues(\.self) as CFDictionary)
            return (read.answer, Array(Self.listed(read.value).prefix(limit)))
        case (.success, _, _): return (.parameterizedAttributeUnsupported, [])
        case (let refused, _, _): return (refused, [])
        }
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? {
        let read = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(read.answer, read.value, reading: attribute.rawValue)
    }

    func parameterized<Parameter, Value>(_ attribute: AXParameterizedAttribute<Parameter, Value>, _ parameter: Parameter) throws(DomainError<AutomationReason>) -> Value? {
        let read: (answer: AXError, value: Value?) = parameterized(attribute, parameter)
        return try answered(read.answer, read.value, reading: attribute.name.rawValue)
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
        let source: (start: Int, styled: NSAttributedString?, indexed: Set<NSAccessibility.ParameterizedAttribute>) =
            switch visible {
            case let range?:
                (range.location, try parameterized(AXParameterizedAttribute<Range<Int>, NSAttributedString>.attributedStringForRange, range.location..<(range.location + range.length)), offered)
            case nil:
                (
                    0,
                    try (offered.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange]) ? parameterized(.textMarkerRangeForUIElement, self) : nil).flatMap {
                        (whole: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.attributedStringForTextMarkerRange, whole)
                    } as? NSAttributedString, []
                )
            }
        let styled: NSAttributedString? = source.styled.flatMap { styled in styled.length > 0 ? styled : nil }
        return try styled.map { (styled: NSAttributedString) throws(DomainError<AutomationReason>) -> [Control.Run] in
            let end = source.start.addingReportingOverflow(styled.length)
            let bounds = try (end.overflow ? Result<Range<Int>, DomainError<AutomationReason>>.failure(failure(.illegalArgument, reading: "text range")) : .success(source.start..<end.partialValue))
                .get()
            let ends = source.indexed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [bounds.lowerBound, bounds.upperBound - 1] : []
            let lines: [Int?] = try ends.map { (index: Int) throws(DomainError<AutomationReason>) -> Int? in try parameterized(AXParameterizedAttribute<Int, Int>.lineForIndex, index) }
            let following =
                switch (lines.first.flatMap(\.self), lines.last.flatMap(\.self)) {
                case let (first?, last?) where last > first && last - first <= styled.length: (first + 1)..<(last + 1)
                default: 0..<0
                }
            let starts: [Int?] = try following.map { (line: Int) throws(DomainError<AutomationReason>) -> Int? in
                try parameterized(AXParameterizedAttribute<Int, Range<Int>>.rangeForLine, line).map(\.lowerBound)
            }
            let breaks = Set(starts.compactMap(\.self).filter(bounds.contains)).map { start in start - source.start }.sorted()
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
                let bounds = (source.start + piece.range.location)..<(source.start + NSMaxRange(piece.range))
                let frame = try source.indexed.contains(.boundsForRange) ? parameterized(AXParameterizedAttribute<Range<Int>, CGRect>.boundsForRange, bounds) : nil
                return Control.Run(
                    range: Control.TextRange(location: bounds.lowerBound, length: bounds.count), text: styled.attributedSubstring(from: piece.range).string, attributes: piece.attributes,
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
        case .attributeUnsupported, .noValue, .parameterizedAttributeUnsupported, .notImplemented: nil
        case .failure, .illegalArgument, .invalidUIElement, .invalidUIElementObserver, .actionUnsupported, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered,
            .cannotComplete, .apiDisabled, .notEnoughPrecision:
            throw failure(answer, reading: attribute)
        @unknown default: throw failure(answer, reading: attribute)
        }
    }

    static func listed(_ payload: CFTypeRef?) -> [AXUIElement] {
        (payload as? [AnyObject]).map { items in items.compactMap(Self.decode) } ?? payload.flatMap(Self.decode).map { element in [element] } ?? []
    }
}
