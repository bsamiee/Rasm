public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
internal import MemberwiseInit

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
        let currentRange = try range.map { range throws(AccessibilityError) in try AttributeValue<AXElementHandle>.characterRange(range).accessibility.required(or: .init(.illegalArgument)) }
        let fields: [String: Any?] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchCurrentElementKey: start?.element, NSAccessibilitySearchCurrentRangeKey: currentRange,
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
    public let description: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func search(_ predicate: SearchPredicate = .init(), file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> [Element] {
        try await search(using: predicate, file: file, line: line) { [client] target throws(AccessibilityError) in try target.search(predicate).map(client.bind) }
    }

    public func count(matching predicate: SearchPredicate = .init(), file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Int {
        try await search(using: predicate, file: file, line: line) { target throws(AccessibilityError) in
            switch predicate.keys.isEmpty {
            case true: return 0
            case false:
                let result = try target.searchAnswer(.init(rawValue: "AXUIElementCountForSearchPredicate"), passing: predicate.parameter(limit: nil))
                return try (AttributeValue<AXElementHandle>.decode(result)?.index).required()
            }
        }
    }

    public func searchText(_ predicate: SearchPredicate, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> [TextSearchResult] {
        try await search(using: predicate, file: file, line: line) { [client] target throws(AccessibilityError) in try target.textMatches(predicate, in: client) }
    }

    private func search<Value: Sendable>(
        using predicate: SearchPredicate, file: StaticString, line: UInt, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await reading(priority: .medium, timeout: nil, file: file, line: line) { target throws(AccessibilityError) in
            _ = try predicate.start?.handle(in: client, relativeTo: self)
            return try operation(target)
        }
    }
}

extension AXUIElement {
    package func search(_ predicate: SearchPredicate) throws(AccessibilityError) -> [AXUIElement] {
        try results(for: predicate, attribute: .uiElementsForSearchPredicateParameterizedAttribute).map { value throws(AccessibilityError) in
            try AccessibilityError.checkCancellation()
            return try AXUIElement.decode(value).required()
        }
    }

    fileprivate func textMatches(_ predicate: SearchPredicate, in client: AccessibilityClient) throws(AccessibilityError) -> [TextSearchResult] {
        try results(for: predicate, attribute: .resultsForSearchPredicateParameterizedAttribute).map { item throws(AccessibilityError) in
            try AccessibilityError.checkCancellation()
            let fields = try (item as? [String: AnyObject]).required()
            let range = try fields[NSAccessibilitySearchResultRangeKey].map { value throws(AccessibilityError) in try (AttributeValue<AXElementHandle>.decode(value)?.characterRange).required() }
            let found = try fields[NSAccessibilitySearchResultElementKey].map { raw throws(AccessibilityError) in try client.bind(AXUIElement.decode(raw).required()) }
            let loader = fields[NSAccessibilitySearchResultLoaderKey].map { CFGetTypeID($0) != CFNullGetTypeID() } ?? false
            let description = try fields[NSAccessibilitySearchResultDescriptionOverrideKey].map { raw throws(AccessibilityError) in try (raw as? String).required() }
            return switch (found, loader) {
            case (nil, false): throw .malformed
            case (.some, _), (_, true): TextSearchResult(element: found, hasLoader: loader, range: range, description: description)
            }
        }
    }

    private func results(for predicate: SearchPredicate, attribute: NSAccessibility.ParameterizedAttribute) throws(AccessibilityError) -> ArraySlice<AnyObject> {
        switch (predicate.keys.isEmpty, predicate.limit) {
        case (true, _), (_, 0?): return []
        default:
            let limit: Int? =
                switch attribute {
                case .uiElementsForSearchPredicateParameterizedAttribute: predicate.limit ?? Int(UInt32.max)
                default: predicate.limit
                }
            let result = try searchAnswer(attribute, passing: predicate.parameter(limit: limit))
            let values: [AnyObject] =
                switch result {
                case let array as [AnyObject]: array
                case is [String: AnyObject] where attribute == .resultsForSearchPredicateParameterizedAttribute: [result]
                default: throw .malformed
                }
            return values.prefix(predicate.limit ?? values.count)
        }
    }

    fileprivate func searchAnswer(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) -> CFTypeRef {
        switch try answer(to: attribute, passing: parameter) {
        case (.success, let value?) where CFGetTypeID(value) != CFNullGetTypeID(): value
        case (.success, .some): throw .null
        case (.success, nil): throw .missing
        case (.notImplemented, _), (.parameterizedAttributeUnsupported, _): throw .unsupported
        case (let refusal, _): throw AccessibilityError(refusal, process: process)
        }
    }
}
