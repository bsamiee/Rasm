internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {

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

    func element(requesting request: AccessibilityElement.Request = .standard) throws(AutomationError) -> AccessibilityElement.Read {
        let read = snapshot(requesting: request)
        _ = try AutomationError.catching { try read.attributes.answered() }
        return read
    }

    func readAttributes(_ names: [NSAccessibility.Attribute]) throws(AutomationError) -> AccessibilityElement.Attributes { try AutomationError.catching { try attributes(names).answered() } }

    func value(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> AttributeValue? { try AutomationError.catching { try self.WindowServer::value(attribute) } }

    func value(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AutomationError) -> CFTypeRef? {
        try AutomationError.catching { try self.WindowServer::value(attribute, passing: parameter) }
    }

    func value<Value>(_ projection: AccessibilityElement.Projection<Value>) throws(AutomationError) -> Value? { try AutomationError.catching { try self.WindowServer::value(projection) } }

    func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>? = nil) throws(AutomationError) -> [AXUIElement] {
        try AutomationError.catching { try self.WindowServer::elements(attribute, in: range) }
    }

    func nativeSearch(_ keys: [NSAccessibilitySearchKey], limit: Int, containing text: String? = nil, visibleOnly: Bool = false) throws(WindowServerError) -> [AXUIElement]? {
        let selector = NSAccessibility.ParameterizedAttribute.uiElementsForSearchPredicateParameterizedAttribute
        let predicate: [String: Any?] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32(clamping: limit), NSAccessibilitySearchCurrentElementKey: self,
            NSAccessibilitySearchDirectionKey: NSAccessibilitySearchDirectionNext, kAXVisibleOnlyKey: visibleOnly ? true : nil, NSAccessibilitySearchTextKey: text
        ]
        let offered = try limit > 0 ? parameterizedAttributes() : []
        let found = try offered.contains(selector) ? self.WindowServer::value(selector, passing: predicate.compactMapValues(\.self) as CFDictionary) : nil
        return found.map { found in Array(Self.referenced(in: found).prefix(limit)) }
    }

    func offers(_ action: NSAccessibility.Action) throws(AutomationError) -> Bool { try AutomationError.catching { try actions().contains(action) } }

    // --- [TEXT]

    func runs(of read: AccessibilityElement) throws(AutomationError) -> (runs: [Control.Run], handles: [AXUIElement]) {
        let offered: Set<NSAccessibility.ParameterizedAttribute> = try AutomationError.catching { try read.subrole == .secureTextField ? [] : parameterizedAttributes() }
        let visible = read.values[.visibleCharacterRange]?.range.flatMap { range in range.length > 0 ? range.location..<(range.location + range.length) : nil }
        let counted = read.values[.numberOfCharacters]?.index.flatMap { count in count > 0 ? 0..<count : nil }
        let offsets = offered.contains(.attributedStringForRange) ? visible ?? counted : nil
        let indexed: NSAttributedString? = try offsets.flatMap { range throws(AutomationError) in try value(.attributedString(in: range)) }
        let source: (start: Int, styled: NSAttributedString?, indexed: Set<NSAccessibility.ParameterizedAttribute>) =
            switch (offsets, indexed) {
            case (let range?, let styled?): (range.lowerBound, styled, offered)
            case (_, _):
                (
                    0,
                    try (offered.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange]) ? value(.textMarkerRangeForUIElement, passing: self) : nil).flatMap {
                        (whole: CFTypeRef) throws(AutomationError) -> CFTypeRef? in try value(.attributedStringForTextMarkerRange, passing: whole)
                    } as? NSAttributedString, []
                )
            }
        let styled: NSAttributedString? = source.styled.flatMap { styled in styled.length > 0 ? styled : nil }
        return try styled.map { (styled: NSAttributedString) throws(AutomationError) -> (runs: [Control.Run], handles: [AXUIElement]) in
            let end = source.start.addingReportingOverflow(styled.length)
            let bounds = try (end.overflow ? Result<Range<Int>, AutomationError>.failure(AutomationError(.illegalArgument, process: process)) : .success(source.start..<end.partialValue)).get()
            let ends = source.indexed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [bounds.lowerBound, bounds.upperBound - 1] : []
            let lines: [Int?] = try ends.map { (index: Int) throws(AutomationError) -> Int? in try value(.line(containing: index)) }
            let following =
                switch (lines.first.flatMap(\.self), lines.last.flatMap(\.self)) {
                case (let first?, let last?) where last > first && last - first <= styled.length: (first + 1)..<(last + 1)
                default: 0..<0
                }
            let starts: [Int?] = try following.map { (line: Int) throws(AutomationError) -> Int? in try value(.range(ofLine: line))?.lowerBound }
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
                let frame = try source.indexed.contains(.boundsForRange) ? value(.bounds(of: bounds)) : nil
                return Control.Run(
                    range: Control.TextRange(location: bounds.lowerBound, length: bounds.count), text: text.substring(with: piece.range), attributes: piece.attributes,
                    frame: frame.flatMap { rect in rect.isEmpty ? nil : rect })
            }
            return (runs, handles.elements)
        } ?? ([], [])
    }

    // --- [WRITING]

    func settable(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> Bool { try AutomationError.catching { try isSettable(attribute) } }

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

extension AccessibilityService {
    func ask<Value: Sendable>(
        _ element: AXUIElement, onBehalfOf process: pid_t? = nil, _ body: @escaping @Sendable (AXUIElement) throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value {
        let answerer = process ?? element.process
        let outcome = try await AutomationError.catching { () async throws(any Error) -> Result<Value, AutomationError> in
            switch answerer {
            case nil: throw WindowServerError.notOpen
            case let pid?: return try await worker(for: pid).access(element) { target in Result { () throws(AutomationError) in try body(target) } }
            }
        }
        return try outcome.get()
    }
}
