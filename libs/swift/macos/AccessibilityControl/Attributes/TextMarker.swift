public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MemberwiseInit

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

public struct TextMarker: Hashable, Sendable, MarkerValue {
    public let owner: Element
    fileprivate let value: AXTextMarker
}

@MemberwiseInit(.internal) public struct TextMarkerRange: Hashable, Sendable, MarkerValue {
    public let owner: Element
    @Init(.internal) fileprivate let value: AXTextMarkerRange
}

extension TextMarker {
    public init(bytes: Span<UInt8>, on owner: Element) throws(AccessibilityError) {
        let marker = try bytes.withUnsafeBufferPointer { buffer throws(AccessibilityError) in try unsafe AXTextMarkerCreate(nil, buffer.baseAddress.required(or: .init(.illegalArgument)), buffer.count)
        }
        self.init(owner: owner, value: marker)
    }

    public func withBytes<Value: ~Copyable, Failure: Error>(_ read: (Span<UInt8>) throws(Failure) -> Value) throws(Failure) -> Value {
        try withExtendedLifetime(value) { marker throws(Failure) in try unsafe read(Span(_unsafeStart: AXTextMarkerGetBytePtr(marker), count: AXTextMarkerGetLength(marker))) }
    }

    public func isEquivalent(
        to other: TextMarker, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Bool { try await owner.reading(priority: priority, timeout: timeout, file: file, line: line) { _ throws(AccessibilityError) in try samePosition(as: other) } }

    fileprivate func samePosition(as other: Self) throws(AccessibilityError) -> Bool {
        try requireValid(with: other)
        let span = try Element.names.rangeForUnorderedMarkers.value(passing: (self, other), on: owner).required(or: .unsupported)
        return try Element.names.lengthForMarkerRange.value(passing: span, on: owner).required(or: .unsupported) == 0
    }

    fileprivate func requireValid(with other: Self) throws(AccessibilityError) {
        try AccessibilityError.require(other.owner == owner, .notOpen)
        let validity = Element.names.isMarkerValid
        try AccessibilityError.require(validity.value(passing: self, on: owner).required(or: .unsupported), .notOpen)
        let last = self == other ? true : try validity.value(passing: other, on: owner).required(or: .unsupported)
        try AccessibilityError.require(last, .notOpen)
    }
}

extension TextMarkerRange {
    public init(from start: TextMarker, to end: TextMarker) throws(AccessibilityError) {
        self.init(owner: start.owner, value: AXTextMarkerRangeCreate(nil, start.value, try end.value(on: start.owner)))
    }

    public var start: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyStartMarker(value)) }
    public var end: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyEndMarker(value)) }

    func selectedOffsets(in whole: AXTextMarkerRange, matching held: Self?) throws(AccessibilityError) -> Range<Int>? {
        let matches: Bool
        switch held {
        case let prior?:
            let sameStart = try start.samePosition(as: prior.start)
            matches = sameStart ? try end.samePosition(as: prior.end) : false
        case nil:
            try start.requireValid(with: end)
            matches = true
        }
        let current = matches ? try owner.rawValue.indices(of: value).required(or: .absent) : nil
        return try current.map { span throws(AccessibilityError) in try owner.rawValue.offsets(of: span, in: whole).required(or: .absent) }
    }

    func text(on target: Element) throws(AccessibilityError) -> String? { try target.rawValue.text(in: value(on: target)) }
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

    public func fullText(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> String? {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try target.fullText() }
    }

    package func textMarkerRange(for attribute: NSAccessibility.Attribute = .selectedTextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.rawAttribute(attribute).map { value throws(AccessibilityError) in try TextMarkerRange(reading: value, on: self) }
    }

    package func textMarkerRange(for offsets: Range<Int>, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.fullTextMarkerRange().flatMap { whole throws(AccessibilityError) in
            try raw.indices(of: whole).flatMap { extent throws(AccessibilityError) in
                try AccessibilityError.require(offsets.lowerBound >= 0 && offsets.upperBound <= extent.count, .init(.illegalArgument))
                return try raw.exactMarkerRange(for: offsets, in: whole, at: extent).map { TextMarkerRange(owner: self, value: $0) }
            }
        }
    }

    package func textOffsets(of range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> Range<Int>? {
        try raw.indices(of: range.value(on: self)).flatMap { span throws(AccessibilityError) in try raw.offsets(of: span, in: raw.fullTextMarkerRange()) }
    }

    package func text(in range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> String? {
        try raw.unprotected { () throws(AccessibilityError) in try range.text(on: self) }.flatMap(\.self)
    }

    public func select(
        _ range: TextMarkerRange, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) {
        try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in try select(range, on: target) }
    }

    package func select(_ range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) { try raw.write(.selectedTextMarkerRange, range.value(on: self)) }
}

extension AXUIElement {
    func fullTextMarkerRange() throws(AccessibilityError) -> AXTextMarkerRange? { try projectedValue(.textMarkerRangeForUIElement, passing: self, decoding: AXTextMarkerRange.decode) }

    fileprivate func offsets(of span: Range<Int>, in whole: AXTextMarkerRange?) throws(AccessibilityError) -> Range<Int>? {
        switch try whole.flatMap(indices(of:)) {
        case let extent? where span.lowerBound >= extent.lowerBound && span.upperBound <= extent.upperBound: (span.lowerBound - extent.lowerBound)..<(span.upperBound - extent.lowerBound)
        default: nil
        }
    }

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
                try AccessibilityError.require(span?.lowerBound == indices.lowerBound + offsets.lowerBound && span?.count == offsets.count, .init(.notEnoughPrecision))
                return range
            }
        }
    }

    func indices(of markers: AXTextMarkerRange) throws(AccessibilityError) -> Range<Int>? {
        let first = AXTextMarkerRangeCopyStartMarker(markers)
        return try index(of: first).flatMap { start throws(AccessibilityError) in
            let last = AXTextMarkerRangeCopyEndMarker(markers)
            let end = first == last ? start : try index(of: last)
            return switch end {
            case let end? where start <= end: start..<end
            case .some: throw .malformed
            case nil: nil
            }
        }
    }

    func marker(at offset: Int, relativeTo origin: Int) throws(AccessibilityError) -> AXTextMarker? {
        let (index, overflow) = origin.addingReportingOverflow(offset)
        try AccessibilityError.require(!overflow && (0..<NSNotFound).contains(index), .init(.illegalArgument))
        return try projectedValue(.textMarkerForIndex, passing: index as NSNumber, decoding: AXTextMarker.decode)
    }

    func index(of marker: AXTextMarker, using attribute: NSAccessibility.ParameterizedAttribute = .indexForTextMarker) throws(AccessibilityError) -> Int? {
        try value(attribute, passing: marker).flatMap { raw throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue().markerIndex }
    }

    // --- [CONTENT]

    package func fullText() throws(AccessibilityError) -> String? { try unprotected { () throws(AccessibilityError) in try documentText(using: fullTextMarkerRange) }.flatMap(\.self) }

    func documentText(using coverage: () throws(AccessibilityError) -> AXTextMarkerRange?) throws(AccessibilityError) -> String? {
        let native = try rawAttribute(.value)
        let direct = (native as? String) ?? (native as? NSAttributedString)?.string
        let count = try value(.numberOfCharacters)?.index.required()
        let indexed: String? =
            switch count {
            case let length? where direct == nil || length > 0 && direct?.utf16.count != length: try text(in: 0..<length)
            default: direct
            }
        let partial = count.map { $0 > 0 && indexed != nil && indexed?.utf16.count != $0 } ?? false
        return switch indexed {
        case let text? where !text.isEmpty && !partial: text
        default:
            switch try coverage().flatMap(text(in:)) {
            case let marked?: marked
            case nil where partial: throw .init(.notEnoughPrecision)
            case nil: indexed
            }
        }
    }

    func text(in range: Range<Int>) throws(AccessibilityError) -> String? {
        try text(.stringForRange, styled: .attributedStringForRange, passing: AttributeValue<AXElementHandle>.characterRange(range).encoded(), length: range.count)
    }

    fileprivate func text(in range: AXTextMarkerRange) throws(AccessibilityError) -> String? { try text(.stringForTextMarkerRange, styled: .attributedStringForTextMarkerRange, passing: range) }

    private func text(
        _ plain: NSAccessibility.ParameterizedAttribute, styled: NSAccessibility.ParameterizedAttribute, passing range: CFTypeRef, length: Int? = nil
    ) throws(AccessibilityError) -> String? {
        switch try projectedValue(plain, passing: range, decoding: { $0 as? String }) {
        case let string? where length == nil || string.utf16.count == length: string
        case let partial: try projectedValue(styled, passing: range, decoding: { ($0 as? NSAttributedString)?.string }) ?? partial
        }
    }
}

extension AttributeValue {
    fileprivate var markerIndex: Int? {
        get throws(AccessibilityError) {
            switch self {
            case .integer(let index) where index.value == -1 || index.value == NSNotFound: nil
            case .unsigned(let index) where index.value == UInt(NSNotFound): nil
            case .real(-1): nil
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
            .init(rawValue: kAXTextMarkerForPositionParameterizedAttribute), encoding: { point, _ throws(AccessibilityError) in try AttributeValue<AXElementHandle>.point(value: point).encoded() },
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
