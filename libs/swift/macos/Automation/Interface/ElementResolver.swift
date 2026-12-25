internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    func failure(_ error: AXError) -> AutomationError { AutomationError(error, process: process) { status in AutomationError(.accessibility(status)) } }

    func answered<Value>(_ answer: AXError, _ value: Value?) throws(AutomationError) -> Value? {
        switch answer {
        case .success: value
        case let absent where absent.isAbsent: nil
        case let refused: throw failure(refused)
        }
    }

    static func listed(_ payload: CFTypeRef?) -> [AXUIElement] {
        (payload as? [AnyObject]).map { items in items.compactMap(Self.decode) } ?? payload.flatMap(Self.decode).map { element in [element] } ?? []
    }

    // --- [IDENTITY]

    var isRemoteWebContent: Bool { actualProcess.map { answering in answering != process } ?? false }

    func drawingWindow(using rows: IdentifiedArrayOf<WindowRecord>) -> CGWindowID? {
        drawingWindowID.map { number in
            let remote: (answering: pid_t, process: pid_t)? =
                switch (actualProcess, process) {
                case (let answering?, let process?) where answering != process: (answering, process)
                case (.some, .some), (nil, _), (_, nil): nil
                }
            let twin: WindowRecord? = remote.flatMap { (remote: (answering: pid_t, process: pid_t)) -> WindowRecord? in
                rows[id: number].flatMap { row in row.title == nil ? nil : row }.flatMap { (drawing: WindowRecord) -> WindowRecord? in
                    let twins: [CGWindowID: WindowRecord] = rows.filter { row in row.bounds == drawing.bounds && row.title == drawing.title }.keyed(by: \.id)
                    return twins.count == 2 && twins[number]?.ownerPID == remote.answering ? twins.values.first { row in row.id != number } : nil
                }.flatMap { (twin: WindowRecord) -> WindowRecord? in
                    let served: pid_t = Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: remote.answering) })[case: \.success] ?? remote.process
                    return twin.ownerPID != remote.answering && twin.ownerPID == served ? twin : nil
                }
            }
            return twin?.id ?? number
        }
    }

    // --- [READING]

    func element(requesting request: AXElementRequest = .standard) throws(AutomationError) -> (element: AccessibilityElement, handles: [AXUIElement]) {
        let read = snapshot(requesting: request)
        return (try answered(read.answer, read.element) ?? read.element, read.handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> AttributeValue? {
        let read: (answer: AXError, value: AttributeValue?) = value(attribute)
        return try answered(read.answer, read.value)
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> [AXUIElement] {
        let read = rawAttribute(attribute)
        return Self.listed(try answered(read.answer, read.value))
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(AutomationError) -> [AXUIElement] {
        let read: (answer: AXError, elements: [AXUIElement]) = elements(attribute, in: window)
        return try answered(read.answer, read.elements) ?? []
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

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(AutomationError) -> CFTypeRef? {
        let read = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(read.answer, read.value)
    }

    func parameterized<Parameter, Value>(_ attribute: AXParameterizedAttribute<Parameter, Value>, _ parameter: Parameter) throws(AutomationError) -> Value? {
        let read: (answer: AXError, value: Value?) = parameterized(attribute, parameter)
        return try answered(read.answer, read.value)
    }

    func readParameterizedAttributes() throws(AutomationError) -> Set<NSAccessibility.ParameterizedAttribute> {
        let read = parameterizedAttributes()
        return try answered(read.answer, read.attributes) ?? []
    }

    func offers(_ action: NSAccessibility.Action) throws(AutomationError) -> Bool {
        let read = actions()
        return try answered(read.answer, read.actions)?.contains(action) == true
    }

    // --- [TEXT]

    func runs(of read: AccessibilityElement) throws(AutomationError) -> (runs: [Control.Run], handles: [AXUIElement]) {
        let offered: Set<NSAccessibility.ParameterizedAttribute> = try read.subrole == .secureTextField ? [] : readParameterizedAttributes()
        let visible = read.values[.visibleCharacterRange]?.range.flatMap { range in range.length > 0 ? range.location..<(range.location + range.length) : nil }
        let counted = read.values[.numberOfCharacters]?.index.flatMap { count in count > 0 ? 0..<count : nil }
        let offsets = offered.contains(.attributedStringForRange) ? visible ?? counted : nil
        let indexed: NSAttributedString? = try offsets.flatMap { range throws(AutomationError) in try parameterized(.attributedStringForRange, range) }
        let source: (start: Int, styled: NSAttributedString?, indexed: Set<NSAccessibility.ParameterizedAttribute>) =
            switch (offsets, indexed) {
            case (let range?, let styled?): (range.lowerBound, styled, offered)
            case (_, _):
                (
                    0,
                    try (offered.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange]) ? parameterized(.textMarkerRangeForUIElement, self) : nil).flatMap {
                        (whole: CFTypeRef) throws(AutomationError) -> CFTypeRef? in try parameterized(.attributedStringForTextMarkerRange, whole)
                    } as? NSAttributedString, []
                )
            }
        let styled: NSAttributedString? = source.styled.flatMap { styled in styled.length > 0 ? styled : nil }
        return try styled.map { (styled: NSAttributedString) throws(AutomationError) -> (runs: [Control.Run], handles: [AXUIElement]) in
            let end = source.start.addingReportingOverflow(styled.length)
            let bounds = try (end.overflow ? Result<Range<Int>, AutomationError>.failure(failure(.illegalArgument)) : .success(source.start..<end.partialValue)).get()
            let ends = source.indexed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [bounds.lowerBound, bounds.upperBound - 1] : []
            let lines: [Int?] = try ends.map { (index: Int) throws(AutomationError) -> Int? in try parameterized(AXParameterizedAttribute<Int, Int>.lineForIndex, index) }
            let following =
                switch (lines.first.flatMap(\.self), lines.last.flatMap(\.self)) {
                case (let first?, let last?) where last > first && last - first <= styled.length: (first + 1)..<(last + 1)
                default: 0..<0
                }
            let starts: [Int?] = try following.map { (line: Int) throws(AutomationError) -> Int? in try parameterized(AXParameterizedAttribute<Int, Range<Int>>.rangeForLine, line).map(\.lowerBound) }
            let breaks = Set(starts.compactMap(\.self).filter(bounds.contains)).map { start in start - source.start }.sorted()
            let segments = sequence(state: 0) { (next: inout Int) -> (range: NSRange, attributes: [NSAttributedString.Key: Any])? in
                (next < styled.length ? next : nil).map { index in
                    var effective = NSRange()
                    let attributes = unsafe styled.attributes(at: index, effectiveRange: &effective)
                    next = NSMaxRange(effective)
                    return (effective, attributes)
                }
            }
            let styledSegments = Array(segments)
            let handles = OrderedSet(styledSegments.flatMap { segment in segment.attributes.values.flatMap { value in AXUIElement.referenced(in: value as CFTypeRef) } })
            let intern = { (element: AXUIElement) in handles.firstIndex(of: element).map(AccessibilityElement.ID.init(rawValue:)) }
            let pieces: [(range: NSRange, attributes: [String: AttributeValue])] = styledSegments.flatMap { segment in
                let attributes: [String: AttributeValue] = Dictionary(
                    uniqueKeysWithValues: segment.attributes.compactMap { key, value in AttributeValue.decode(value as CFTypeRef, interning: intern).map { decoded in (key.rawValue, decoded) } })
                let end = NSMaxRange(segment.range)
                let first = breaks.partitioningIndex { $0 > segment.range.location }
                let last = breaks.partitioningIndex { $0 >= end }
                let cuts = chain(chain([segment.range.location], breaks[first..<last]), [end])
                return cuts.adjacentPairs().map { lower, upper in (range: NSRange(location: lower, length: upper - lower), attributes: attributes) }
            }
            let text = styled.string as NSString
            let runs = try pieces.map { piece throws(AutomationError) -> Control.Run in
                let bounds = (source.start + piece.range.location)..<(source.start + NSMaxRange(piece.range))
                let frame = try source.indexed.contains(.boundsForRange) ? parameterized(AXParameterizedAttribute<Range<Int>, CGRect>.boundsForRange, bounds) : nil
                return Control.Run(
                    range: Control.TextRange(location: bounds.lowerBound, length: bounds.count), text: text.substring(with: piece.range), attributes: piece.attributes,
                    frame: frame.flatMap { rect in rect.isEmpty ? nil : rect })
            }
            return (runs, handles.elements)
        } ?? ([], [])
    }

    // --- [WRITING]

    func settable(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> Bool {
        let status = isSettable(attribute)
        return try answered(status.answer, status.settable) ?? false
    }

    func becomeMain() throws(AutomationError) -> AXError {
        switch try (value(.main)?.bool, settable(.main)) {
        case (true?, _), (_, false): .success
        case (_, true): writeAttribute(.main, value: true as NSNumber)
        }
    }

    func scroll(to goal: Double) throws(AutomationError) -> Double? {
        switch writeAttribute(.value, value: goal as NSNumber) {
        case .success: try value(.value)?.number
        case let answer: throw .init(answer, process: process, call: .action)
        }
    }
}
