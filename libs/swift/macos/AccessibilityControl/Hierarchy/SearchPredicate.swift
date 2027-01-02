public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
public import Foundation
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SearchPredicate: Sendable {
    public var keys: [NSAccessibilitySearchKey] = [.anyTypeSearchKey]
    public var direction: NSAccessibilityCustomRotor.SearchDirection = .next
    @Init(default: nil) public var start: Element?
    @Init(default: nil) public var range: TextRangeAnchor?
    @Init(default: nil) public var limit: Int?
    @Init(default: nil) public var text: String?
    @Init(default: nil) public var visibleOnly: Bool?
    @Init(default: nil) public var immediateDescendantsOnly: Bool?

    fileprivate func fields(on receiver: Element) throws(AccessibilityError) -> [String: AttributeValue<Element>] {
        let maximum = try UInt32(exactly: limit ?? Int(UInt32.max)).required(or: .init(.illegalArgument))
        let current: AttributeValue<Element>? =
            switch range {
            case .indexed(let span)?: .characterRange(span)
            case .markers(let span)?: try TextMarkerRange.attributeCodec.encode(span, start ?? receiver)
            case nil: nil
            }
        let fields: [String: AttributeValue<Element>?] = [
            NSAccessibilitySearchIdentifiersKey: .list(values: keys.map { .text(value: $0.rawValue) }), NSAccessibilitySearchCurrentElementKey: start.map(AttributeValue.element(id:)),
            NSAccessibilitySearchCurrentRangeKey: current,
            NSAccessibilitySearchDirectionKey: .text(value: direction == .next ? NSAccessibilitySearchDirectionNext : NSAccessibilitySearchDirectionPrevious),
            NSAccessibilitySearchResultsLimitKey: .integer(value: Int(maximum)), NSAccessibilitySearchTextKey: text.map(AttributeValue.text(value:)),
            kAXSearchVisibleOnlyKey: visibleOnly.map(AttributeValue.bool(value:)), kAXSearchImmediateDescendantsOnlyKey: immediateDescendantsOnly.map(AttributeValue.bool(value:))
        ]
        return fields.compactMapValues(\.self)
    }
}

extension SearchPredicate: AttributeCodable {
    public static var attributeCodec: AttributeCodec<Self> { .init(encoding: { predicate, receiver throws(AccessibilityError) in .record(fields: try predicate.fields(on: receiver)) }) }
}

public struct TextSearchResult: Sendable {
    public let element: Element?
    public let loader: Data?
    public let range: TextRangeAnchor?
    public let description: String?

    fileprivate init(reading value: AnyObject?, on receiver: Element) throws(AccessibilityError) {
        let fields = try (value as? [String: AnyObject]).required()
        let found = try fields[NSAccessibilitySearchResultElementKey].map { raw throws(AccessibilityError) in try receiver.bind(AXUIElement.decode(raw).required()) }
        let archive = try fields[NSAccessibilitySearchResultLoaderKey].flatMap { token throws(AccessibilityError) -> Data? in
            try CFGetTypeID(token) == CFNullGetTypeID() ? nil : AccessibilityError.catching { try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) }
        }
        try AccessibilityError.require(found != nil || archive != nil, .malformed)
        (element, loader) = (found, archive)
        range = try fields[NSAccessibilitySearchResultRangeKey].map { raw throws(AccessibilityError) in try TextRangeAnchor(reading: raw, on: found ?? receiver) }
        description = try fields[NSAccessibilitySearchResultDescriptionOverrideKey].map { raw throws(AccessibilityError) in try (raw as? String).required() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element.Names {
    public var rangesForSearchPredicate: ParameterizedAttribute<SearchPredicate, [TextRangeAnchor]> {
        .init(.init(rawValue: kAXRangesForSearchPredicateParameterizedAttribute), requiresPeer: true, input: .standard) { value, element throws(AccessibilityError) in
            try CFArray.members(of: value).map { raw throws(AccessibilityError) in try TextRangeAnchor(reading: raw.required(), on: element) }
        }
    }

    public var resultsForSearchPredicate: ParameterizedAttribute<SearchPredicate, [TextSearchResult]> {
        .init(.resultsForSearchPredicateParameterizedAttribute, requiresPeer: true, input: .standard) { value, element throws(AccessibilityError) in
            try CFArray.members(of: value).map { raw throws(AccessibilityError) in try TextSearchResult(reading: raw, on: element) }
        }
    }

    public var uiElementCountForSearchPredicate: ParameterizedAttribute<SearchPredicate, Int> {
        .init(.init(rawValue: kAXUIElementCountForSearchPredicateParameterizedAttribute), requiresPeer: true, input: .standard, output: .index)
    }

    public var uiElementsForSearchPredicate: ParameterizedAttribute<SearchPredicate, [Element]> { .init(.uiElementsForSearchPredicateParameterizedAttribute, requiresPeer: true) }
}

extension TextRangeAnchor {
    fileprivate init(reading value: CFTypeRef, on owner: Element) throws(AccessibilityError) {
        self =
            switch try AttributeValue.observe(value).requiredValue() {
            case .textMarkerRange(let start, let end): .markers(TextMarkerRange(startBytes: start.span, endBytes: end.span, on: owner))
            case let indexed: .indexed(try indexed.characterRange.required())
            }
    }
}

extension CFArray { fileprivate static func members(of value: CFTypeRef) -> [AnyObject?] { decode(value).map { Array($0.objects) } ?? [value] } }

extension AXUIElement {
    package func search(_ predicate: SearchPredicate, on receiver: Element) throws(AccessibilityError) -> [AXUIElement] {
        let parameter = try receiver.client.resolveHandles(in: SearchPredicate.attributeCodec.encode(predicate, receiver), relativeTo: receiver).encoded()
        let answer = try predicate.keys.isEmpty || predicate.limit == 0 ? nil : value(.uiElementsForSearchPredicateParameterizedAttribute, passing: parameter).required(or: .unsupported)
        return try answer.map { found throws(AccessibilityError) in try CFArray.members(of: found).map { raw throws(AccessibilityError) in try raw.flatMap(AXUIElement.decode).required() } } ?? []
    }
}
