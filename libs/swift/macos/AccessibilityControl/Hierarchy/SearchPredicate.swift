public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SearchPredicate: Sendable {
    public enum Direction: String, Codable, CaseIterable, Sendable {
        case next
        case previous

        fileprivate var identifier: String {
            switch self {
            case .next: NSAccessibilitySearchDirectionNext
            case .previous: NSAccessibilitySearchDirectionPrevious
            }
        }
    }

    public var keys: [NSAccessibilitySearchKey] = [.anyTypeSearchKey]
    public var direction: Direction = .next
    @Init(default: nil) public var start: Element?
    @Init(default: nil) public var range: Range<Int>?
    @Init(default: nil) public var limit: Int?
    @Init(default: nil) public var text: String?
    @Init(default: nil) public var visibleOnly: Bool?
    @Init(default: nil) public var immediateDescendantsOnly: Bool?

    fileprivate func parameter(limit: Int?) throws(AccessibilityError) -> CFDictionary {
        let maximum = try limit.map { value throws(AccessibilityError) in try UInt32(exactly: value).required(or: .init(.illegalArgument)) }
        let currentRange = try range.map { range throws(AccessibilityError) in try AttributeValue<AXElementHandle>.characterRange(range).encoded() }
        let current = try start.map { first throws(AccessibilityError) in try ProcessRequests.currentWorker.required(or: .notOpen).timed(first.element) }
        let fields: [String: Any?] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchCurrentElementKey: current, NSAccessibilitySearchCurrentRangeKey: currentRange,
            NSAccessibilitySearchDirectionKey: direction.identifier, NSAccessibilitySearchResultsLimitKey: maximum, NSAccessibilitySearchTextKey: text, "AXVisibleOnly": visibleOnly,
            "AXImmediateDescendantsOnly": immediateDescendantsOnly
        ]
        return fields.compactMapValues(\.self) as CFDictionary
    }
}

public struct TextSearchResult: Sendable {
    public let element: Element?
    public let hasLoader: Bool
    public let range: Range<Int>?
    public let markerRange: TextMarkerRange?
    public let description: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func search(
        _ predicate: SearchPredicate = .init(), priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [Element] {
        try await search(using: predicate, priority: priority, timeout: timeout, file: file, line: line) { [client] target throws(AccessibilityError) in
            try target.search(predicate, binding: client.bind)
        }
    }

    public func count(
        matching predicate: SearchPredicate = .init(), priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Int {
        try await search(using: predicate, priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in
            let result = predicate.keys.isEmpty ? nil : try target.searchAnswer(.init(rawValue: "AXUIElementCountForSearchPredicate"), passing: predicate.parameter(limit: nil))
            return try result.map { value throws(AccessibilityError) in try (AttributeValue<AXElementHandle>.decode(value)?.index).required() } ?? 0
        }
    }

    public func searchText(
        _ predicate: SearchPredicate, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [TextSearchResult] {
        try await search(using: predicate, priority: priority, timeout: timeout, file: file, line: line) { [client] target throws(AccessibilityError) in try target.textMatches(predicate, in: client) }
    }

    private func search<Value: Sendable>(
        using predicate: SearchPredicate, priority: AccessibilityClient.Priority, timeout: Duration?, file: StaticString, line: UInt,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        let start = client.currentInstant()
        do throws(AccessibilityError) {
            let result = try await access(priority: priority, timeout: timeout, startingAt: start) { target throws(AccessibilityError) in
                _ = try predicate.start?.handle(in: client, relativeTo: self)
                return try operation(target)
            }
            try client.requireOpen()
            try client.requireTime(requestTimeout(limitedTo: timeout), startingAt: start)
            return result
        } catch { throw error.located(file: file, line: line) }
    }
}

extension AXUIElement {
    package func search(_ predicate: SearchPredicate) throws(AccessibilityError) -> [AXUIElement] { try search(predicate) { $0 } }

    fileprivate func search<Value>(_ predicate: SearchPredicate, binding bind: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> [Value] {
        try results(for: predicate, attribute: .uiElementsForSearchPredicateParameterizedAttribute) { value throws(AccessibilityError) in try bind(AXUIElement.decode(value).required()) }
    }

    fileprivate func textMatches(_ predicate: SearchPredicate, in client: AccessibilityClient) throws(AccessibilityError) -> [TextSearchResult] {
        try results(for: predicate, attribute: .resultsForSearchPredicateParameterizedAttribute) { item throws(AccessibilityError) in
            let fields = try (item as? [String: AnyObject]).required()
            let found = try fields[NSAccessibilitySearchResultElementKey].map { raw throws(AccessibilityError) in try client.bind(AXUIElement.decode(raw).required()) }
            let location = fields[NSAccessibilitySearchResultRangeKey]
            let markers = try location.flatMap(AXTextMarkerRange.decode).map { span throws(AccessibilityError) in TextMarkerRange(owner: try found.required(), value: span) }
            let range =
                markers == nil
                ? try location.map { value throws(AccessibilityError) in
                    let span: AttributeValue<AXElementHandle> =
                        switch value as? NSRange {
                        case let range?: .range(location: range.location, length: range.length)
                        case nil: try AttributeValue.observe(value).requiredValue()
                        }
                    return try span.characterRange.required()
                } : nil
            let loader = fields[NSAccessibilitySearchResultLoaderKey].map { CFGetTypeID($0) != CFNullGetTypeID() } ?? false
            let description = try fields[NSAccessibilitySearchResultDescriptionOverrideKey].map { raw throws(AccessibilityError) in try (raw as? String).required() }
            try AccessibilityError.require(found != nil || loader, .malformed)
            return TextSearchResult(element: found, hasLoader: loader, range: range, markerRange: markers, description: description)
        }
    }

    fileprivate func searchAnswer(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) -> CFTypeRef {
        switch try answer(to: attribute, passing: parameter) {
        case (.success, let value?) where CFGetTypeID(value) != CFNullGetTypeID(): value
        case (.success, .some): throw .null
        case (.success, nil): throw .missing
        case (.notImplemented, _), (.attributeUnsupported, _), (.parameterizedAttributeUnsupported, _): throw .unsupported
        case (let answer, _): throw answer.responseError()
        }
    }

    private func results<Value>(
        for predicate: SearchPredicate, attribute: NSAccessibility.ParameterizedAttribute, decoding decode: (AnyObject) throws(AccessibilityError) -> Value
    ) throws(AccessibilityError) -> [Value] {
        switch (predicate.keys.isEmpty, predicate.limit) {
        case (true, _), (_, 0?): return []
        default:
            let isElementSearch = attribute == .uiElementsForSearchPredicateParameterizedAttribute
            let parameter = try predicate.parameter(limit: predicate.limit ?? (isElementSearch ? Int(UInt32.max) : nil))
            func answer() throws(AccessibilityError) -> CFTypeRef {
                do throws(AccessibilityError) { return try searchAnswer(attribute, passing: parameter) } catch
                    where error.cause == .unsupported && !isElementSearch && predicate.keys == [.misspelledWordSearchKey]
                { return try searchAnswer(.init(rawValue: "AXRangesForSearchPredicate"), passing: parameter) }
            }
            let result = try answer()
            let end = ProcessRequests.deadline
            let worker = try ProcessRequests.currentWorker.required(or: .notOpen)
            func project(_ item: AnyObject?) throws(AccessibilityError) -> Value {
                try AccessibilityError.checkCancellation()
                try AccessibilityError.require(end.map { worker.currentInstant() < $0 } ?? true, .system(.timedOut))
                return try decode(item.required())
            }
            return switch CFArray.decode(result) {
            case let array?: try array.objects.prefix(predicate.limit ?? .max).map(project)
            case nil where !isElementSearch && CFGetTypeID(result) == CFDictionaryGetTypeID(): [try project(result)]
            case nil: throw .malformed
            }
        }
    }
}
