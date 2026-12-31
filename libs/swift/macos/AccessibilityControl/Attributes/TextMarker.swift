public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private protocol MarkerValue {
    associatedtype Native: CoreFoundationType
    var owner: Element { get }
    var value: Native { get }
    init(owner: Element, value: Native)
}

extension MarkerValue {
    fileprivate init(reading value: CFTypeRef, on owner: Element) throws(AccessibilityError) { self.init(owner: owner, value: try Native.decode(value).required()) }

    fileprivate func value(on target: Element) throws(AccessibilityError) -> Native {
        try AccessibilityError.require(target == owner, .notOpen)
        return value
    }
}

public struct TextMarker: Sendable, MarkerValue {
    public let owner: Element
    fileprivate let value: AXTextMarker
}

public struct TextMarkerRange: Sendable, MarkerValue {
    public let owner: Element
    fileprivate let value: AXTextMarkerRange
}

extension TextMarkerRange {
    public init(from start: TextMarker, to end: TextMarker) throws(AccessibilityError) {
        self.init(owner: start.owner, value: AXTextMarkerRangeCreate(nil, start.value, try end.value(on: start.owner)))
    }

    public var start: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyStartMarker(value)) }
    public var end: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyEndMarker(value)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func textMarker(
        for attribute: NSAccessibility.Attribute, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> TextMarker? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in
            try target.rawAttribute(attribute).map { value throws(AccessibilityError) in try TextMarker(reading: value, on: self) }
        }
    }

    public func textMarkerRange(
        for attribute: NSAccessibility.Attribute = .selectedTextMarkerRange, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> TextMarkerRange? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try textMarkerRange(for: attribute, on: target) }
    }

    public func textMarkerRange(
        for offsets: Range<Int>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> TextMarkerRange? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try textMarkerRange(for: offsets, on: target) }
    }

    public func textOffsets(
        of range: TextMarkerRange, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Range<Int>? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try textOffsets(of: range, on: target) }
    }

    public func text(
        in range: TextMarkerRange, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> String? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try text(in: range, on: target) }
    }

    package func textMarkerRange(for attribute: NSAccessibility.Attribute = .selectedTextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.rawAttribute(attribute).map { value throws(AccessibilityError) in try TextMarkerRange(reading: value, on: self) }
    }

    package func textMarkerRange(for offsets: Range<Int>, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.fullTextMarkerRange().flatMap { whole throws(AccessibilityError) in
            try raw.indices(of: whole).flatMap { extent throws(AccessibilityError) in
                try AccessibilityError.require(offsets.lowerBound >= 0 && offsets.upperBound <= extent.count, .accessibility(AccessibilityStatus(.illegalArgument)))
                return try raw.exactMarkerRange(for: offsets, in: whole, at: extent).map { TextMarkerRange(owner: self, value: $0) }
            }
        }
    }

    package func textOffsets(of range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> Range<Int>? {
        let markers = try range.value(on: self)
        let extent = try raw.fullTextMarkerRange().flatMap(raw.indices(of:))
        return try extent.flatMap { extent throws(AccessibilityError) in
            switch try raw.indices(of: markers) {
            case let span? where span.lowerBound >= extent.lowerBound && span.upperBound <= extent.upperBound: (span.lowerBound - extent.lowerBound)..<(span.upperBound - extent.lowerBound)
            default: nil
            }
        }
    }

    package func text(in range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> String? {
        try raw.unprotected { () throws(AccessibilityError) in try raw.text(in: range.value(on: self)) }.flatMap(\.self)
    }

    public func select(
        _ range: TextMarkerRange, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) {
        try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try select(range, on: target) }
    }

    package func select(_ range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) { try raw.write(.selectedTextMarkerRange, range.value(on: self)) }
}

extension AXUIElement {
    fileprivate func text(in range: AXTextMarkerRange) throws(AccessibilityError) -> String? { try projectedValue(.stringForTextMarkerRange, passing: range, projecting: \.text) }

    // --- [MARKER_RANGES]

    func fullTextMarkerRange() throws(AccessibilityError) -> AXTextMarkerRange? { try projectedValue(.textMarkerRangeForUIElement, passing: self, decoding: AXTextMarkerRange.decode) }

    func exactMarkerRange(for offsets: Range<Int>, in whole: AXTextMarkerRange, at indices: Range<Int>) throws(AccessibilityError) -> AXTextMarkerRange? {
        func endpoint(_ offset: Int) throws(AccessibilityError) -> AXTextMarker? {
            switch offset {
            case 0: AXTextMarkerRangeCopyStartMarker(whole)
            case indices.count: AXTextMarkerRangeCopyEndMarker(whole)
            default: try marker(at: offset, relativeTo: indices.lowerBound)
            }
        }
        switch offsets {
        case 0..<indices.count: return whole
        default:
            let range = try endpoint(offsets.lowerBound).flatMap { start throws(AccessibilityError) in
                offsets.isEmpty ? AXTextMarkerRangeCreate(nil, start, start) : try endpoint(offsets.upperBound).map { AXTextMarkerRangeCreate(nil, start, $0) }
            }
            return try range.map { range throws(AccessibilityError) in
                let span = try self.indices(of: range)
                try AccessibilityError.require(span?.lowerBound == indices.lowerBound + offsets.lowerBound && span?.count == offsets.count, .accessibility(AccessibilityStatus(.notEnoughPrecision)))
                return range
            }
        }
    }

    func indices(of markers: AXTextMarkerRange) throws(AccessibilityError) -> Range<Int>? {
        try index(of: AXTextMarkerRangeCopyStartMarker(markers)).flatMap { start throws(AccessibilityError) in
            switch try index(of: AXTextMarkerRangeCopyEndMarker(markers)) {
            case let end? where start <= end: start..<end
            case .some: throw .malformed
            case nil: nil
            }
        }
    }

    func marker(at offset: Int, relativeTo origin: Int) throws(AccessibilityError) -> AXTextMarker? {
        let (index, overflow) = origin.addingReportingOverflow(offset)
        try AccessibilityError.require(!overflow && (0..<NSNotFound).contains(index), .accessibility(AccessibilityStatus(.illegalArgument)))
        return try projectedValue(.textMarkerForIndex, passing: index as NSNumber, decoding: AXTextMarker.decode)
    }

    func index(of marker: AXTextMarker, using attribute: NSAccessibility.ParameterizedAttribute = .indexForTextMarker) throws(AccessibilityError) -> Int? {
        try value(attribute, passing: marker).flatMap { raw throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue().markerIndex }
    }
}

extension AttributeValue {
    fileprivate var markerIndex: Int? {
        get throws(AccessibilityError) {
            switch integer ?? self[case: \.real].flatMap(Int.init(exactly:)) {
            case .some(-1), .some(NSNotFound): nil
            default: try index.required()
            }
        }
    }
}

extension ParameterizedAttribute where Input: MarkerValue {
    fileprivate init(position name: String) where Value == Int {
        self.init(
            .init(rawValue: name), encoding: { input, receiver throws(AccessibilityError) in try input.value(on: receiver) },
            decoding: { raw, _ throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue().markerIndex.required(or: .absent) })
    }

    fileprivate init(_ name: String, decoding project: @escaping @Sendable (AttributeValue<Element>) -> Value?) {
        self.init(
            .init(rawValue: name), encoding: { input, receiver throws(AccessibilityError) in try input.value(on: receiver) },
            decoding: { value, receiver throws(AccessibilityError) in try project(receiver.client.bind(AttributeValue.observe(value).requiredValue())).required() })
    }

    fileprivate init(_ name: String) where Value: MarkerValue {
        self.init(.init(rawValue: name), encoding: { input, receiver throws(AccessibilityError) in try input.value(on: receiver) }, decoding: Value.init(reading:on:))
    }
}

extension ParameterizedAttribute where Input == Int, Value: MarkerValue {
    fileprivate init(_ name: String) {
        self.init(
            .init(rawValue: name),
            encoding: { index, _ throws(AccessibilityError) in try AttributeValue<AXElementHandle>.integer(value: index).index.required(or: .init(.illegalArgument)) as NSNumber },
            decoding: Value.init(reading:on:))
    }
}

extension Element.Names {

    // --- [PROJECTIONS]

    public var attributedStringForMarkerRange: ParameterizedAttribute<TextMarkerRange, AttributedText<Element>> {
        .init(kAXAttributedStringForTextMarkerRangeParameterizedAttribute, decoding: \.attributedText)
    }
    public var boundsForMarkerRange: ParameterizedAttribute<TextMarkerRange, CGRect> { .init(kAXBoundsForTextMarkerRangeParameterizedAttribute, decoding: \.rect) }
    public var elementForMarker: ParameterizedAttribute<TextMarker, Element> { .init(kAXUIElementForTextMarkerParameterizedAttribute, decoding: \.element) }
    public var indexForMarker: ParameterizedAttribute<TextMarker, Int> { .init(position: kAXIndexForTextMarkerParameterizedAttribute) }
    public var isMarkerValid: ParameterizedAttribute<TextMarker, Bool> { .init(kAXTextMarkerIsValidParameterizedAttribute, decoding: \.bool) }
    public var lengthForMarkerRange: ParameterizedAttribute<TextMarkerRange, Int> { .init(kAXLengthForTextMarkerRangeParameterizedAttribute, decoding: \.index) }
    public var lineForMarker: ParameterizedAttribute<TextMarker, Int> { .init(position: kAXLineForTextMarkerParameterizedAttribute) }
    public var markerForIndex: ParameterizedAttribute<Int, TextMarker> { .init(kAXTextMarkerForIndexParameterizedAttribute) }
    public var markerForPosition: ParameterizedAttribute<CGPoint, TextMarker> {
        .init(
            .init(rawValue: kAXTextMarkerForPositionParameterizedAttribute),
            encoding: { point, _ throws(AccessibilityError) in try AttributeValue<AXElementHandle>.point(value: point).accessibility.required(or: .init(.illegalArgument)) },
            decoding: TextMarker.init(reading:on:))
    }
    public var markerRangeForElement: ParameterizedAttribute<Element, TextMarkerRange> {
        .init(
            .textMarkerRangeForUIElement, encoding: { subject, receiver throws(AccessibilityError) in try subject.handle(in: receiver.client, relativeTo: receiver).element },
            decoding: TextMarkerRange.init(reading:on:))
    }
    public var markerRangeForLine: ParameterizedAttribute<Int, TextMarkerRange> { .init(kAXTextMarkerRangeForLineParameterizedAttribute) }
    public var rangeForUnorderedMarkers: ParameterizedAttribute<(TextMarker, TextMarker), TextMarkerRange> {
        .init(
            .init(rawValue: kAXTextMarkerRangeForUnorderedTextMarkersParameterizedAttribute),
            encoding: { endpoints, receiver throws(AccessibilityError) in try [endpoints.0.value(on: receiver), endpoints.1.value(on: receiver)] as CFArray },
            decoding: TextMarkerRange.init(reading:on:))
    }
    public var stringForMarkerRange: ParameterizedAttribute<TextMarkerRange, String> { .init(kAXStringForTextMarkerRangeParameterizedAttribute, decoding: \.text) }

    // --- [NAVIGATION]

    public var nextCharacter: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXNextTextMarkerForTextMarkerParameterizedAttribute) }
    public var previousCharacter: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXPreviousTextMarkerForTextMarkerParameterizedAttribute) }
    public var nextWordEnd: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXNextWordEndTextMarkerForTextMarkerParameterizedAttribute) }
    public var previousWordStart: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXPreviousWordStartTextMarkerForTextMarkerParameterizedAttribute) }
    public var nextLineEnd: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXNextLineEndTextMarkerForTextMarkerParameterizedAttribute) }
    public var previousLineStart: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXPreviousLineStartTextMarkerForTextMarkerParameterizedAttribute) }
    public var nextSentenceEnd: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXNextSentenceEndTextMarkerForTextMarkerParameterizedAttribute) }
    public var previousSentenceStart: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXPreviousSentenceStartTextMarkerForTextMarkerParameterizedAttribute) }
    public var nextParagraphEnd: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXNextParagraphEndTextMarkerForTextMarkerParameterizedAttribute) }
    public var previousParagraphStart: ParameterizedAttribute<TextMarker, TextMarker> { .init(kAXPreviousParagraphStartTextMarkerForTextMarkerParameterizedAttribute) }

    // --- [TEXT_RANGES]

    public var leftWord: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXLeftWordTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var rightWord: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXRightWordTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var lineContainingMarker: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXLineTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var leftLine: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXLeftLineTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var rightLine: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXRightLineTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var sentenceContainingMarker: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXSentenceTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var paragraphContainingMarker: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXParagraphTextMarkerRangeForTextMarkerParameterizedAttribute) }
    public var styleRange: ParameterizedAttribute<TextMarker, TextMarkerRange> { .init(kAXStyleTextMarkerRangeForTextMarkerParameterizedAttribute) }
}
