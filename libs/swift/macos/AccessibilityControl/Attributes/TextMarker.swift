public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextMarker: Hashable, Sendable {
    public enum Unit: Sendable { case character, word, line, sentence, paragraph }
    public enum Side: Sendable { case left, right }
    public enum Enclosure: Sendable {
        case word(Side)
        case line(Side? = nil)
        case sentence, paragraph, style
    }

    public let owner: Element
    let value: AXTextMarker

    public func withBytes<Value: ~Copyable, Failure: Error>(_ read: (Span<UInt8>) throws(Failure) -> Value) throws(Failure) -> Value {
        try withExtendedLifetime(value) { marker throws(Failure) in try unsafe read(Span(_unsafeStart: AXTextMarkerGetBytePtr(marker), count: AXTextMarkerGetLength(marker))) }
    }

    public func isEquivalent(to other: TextMarker) async throws(AccessibilityError) -> Bool { try await owner.access { _ throws(AccessibilityError) in try samePosition(as: other) } }

    fileprivate func samePosition(as other: Self) throws(AccessibilityError) -> Bool {
        try requireValid(with: other)
        let span = try Element.names.rangeForUnorderedMarkers.value(passing: (self, other), on: owner).required(or: .unsupported)
        return try Element.names.lengthForMarkerRange.value(passing: span, on: owner).required(or: .unsupported) == 0
    }

    fileprivate func requireValid(with other: Self) throws(AccessibilityError) {
        try AccessibilityError.require(other.owner == owner, .notOpen)
        try Set([self, other]).forEach { marker throws(AccessibilityError) in
            try AccessibilityError.require(Element.names.isMarkerValid.value(passing: marker, on: owner).required(or: .unsupported), .notOpen)
        }
    }
}

public struct TextMarkerRange: Hashable, Sendable {
    public let owner: Element
    let value: AXTextMarkerRange

    public var start: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyStartMarker(value)) }
    public var end: TextMarker { TextMarker(owner: owner, value: AXTextMarkerRangeCopyEndMarker(value)) }

    fileprivate func value(on target: Element) throws(AccessibilityError) -> AXTextMarkerRange {
        try AccessibilityError.require(target == owner, .notOpen)
        return value
    }

    func selectedOffsets(in whole: AXTextMarkerRange, matching held: Self?) throws(AccessibilityError) -> Range<Int>? {
        let matches: Bool
        switch held {
        case let prior?:
            let sameStart = try start.samePosition(as: prior.start)
            matches = try sameStart ? end.samePosition(as: prior.end) : false
        case nil:
            try start.requireValid(with: end)
            matches = true
        }
        let current = try matches ? owner.rawValue.indices(of: value).required(or: .absent) : nil
        return try current.map { span throws(AccessibilityError) in try owner.rawValue.offsets(of: span, in: whole).required(or: .absent) }
    }
}

public enum TextRangeAnchor: Hashable, Sendable {
    case indexed(Range<Int>)
    case markers(TextMarkerRange)

    func offsets(on target: Element) throws(AccessibilityError) -> Range<Int> {
        switch self {
        case .indexed(let range): range
        case .markers(let range): try target.textOffsets(of: range, on: target.rawValue).required(or: .unsupported)
        }
    }
}

extension TextMarker: AttributeCodable {
    public static var attributeCodec: AttributeCodec<Self> {
        .init(
            decoding: { value, owner throws(AccessibilityError) in
                let bytes = try value.required(as: { $0[case: \.textMarker] })
                return Self(bytes: bytes.span, on: owner)
            },
            encoding: { marker, receiver throws(AccessibilityError) in
                try AccessibilityError.require(marker.owner == receiver, .notOpen)
                return .textMarker(bytes: marker.value.bytes)
            })
    }

    public init(bytes: Span<UInt8>, on owner: Element) { self.init(owner: owner, value: .make(bytes)) }
}

extension TextMarkerRange: AttributeCodable {
    public static var attributeCodec: AttributeCodec<Self> {
        .init(
            decoding: { value, owner throws(AccessibilityError) in
                let (start, end) = try value.required(as: { $0[case: \.textMarkerRange] })
                return Self(startBytes: start.span, endBytes: end.span, on: owner)
            },
            encoding: { range, receiver throws(AccessibilityError) in
                try AccessibilityError.require(range.owner == receiver, .notOpen)
                return .textMarkerRange(start: range.start.value.bytes, end: range.end.value.bytes)
            })
    }

    public init(startBytes: Span<UInt8>, endBytes: Span<UInt8>, on owner: Element) { self.init(owner: owner, value: .make(startBytes, endBytes)) }

    public init(from start: TextMarker, to end: TextMarker) throws(AccessibilityError) {
        try AccessibilityError.require(end.owner == start.owner, .notOpen)
        self.init(owner: start.owner, value: AXTextMarkerRangeCreate(nil, start.value, end.value))
    }
}

extension AXTextMarker {
    static func make(_ bytes: Span<UInt8>) -> AXTextMarker {
        bytes.withUnsafeBufferPointer { buffer in withUnsafePointer(to: UInt8.zero) { empty in unsafe AXTextMarkerCreate(nil, buffer.baseAddress ?? empty, buffer.count) } }
    }

    var bytes: Data { unsafe Data(bytes: AXTextMarkerGetBytePtr(self), count: AXTextMarkerGetLength(self)) }
}

extension AXTextMarkerRange {
    static func make(_ start: Span<UInt8>, _ end: Span<UInt8>) -> AXTextMarkerRange {
        start.withUnsafeBufferPointer { first in
            end.withUnsafeBufferPointer { last in
                withUnsafePointer(to: UInt8.zero) { empty in unsafe AXTextMarkerRangeCreateWithBytes(nil, first.baseAddress ?? empty, first.count, last.baseAddress ?? empty, last.count) }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func textMarkerRange(for offsets: Range<Int>) async throws(AccessibilityError) -> TextMarkerRange? {
        try await access { target throws(AccessibilityError) in try textMarkerRange(for: offsets, on: target) }
    }

    public func textOffsets(of range: TextMarkerRange) async throws(AccessibilityError) -> Range<Int>? {
        try await access { target throws(AccessibilityError) in try textOffsets(of: range, on: target) }
    }

    public func text(in range: TextMarkerRange) async throws(AccessibilityError) -> String? { try await access { target throws(AccessibilityError) in try text(in: range, on: target) } }

    public func fullText() async throws(AccessibilityError) -> String? { try await access { target throws(AccessibilityError) in try target.fullText() } }

    package func textMarkerRange(for attribute: NSAccessibility.Attribute = .selectedTextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.rawAttribute(attribute).map { value throws(AccessibilityError) in TextMarkerRange(owner: self, value: try AXTextMarkerRange.decode(value).required()) }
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
        try raw.unprotected { () throws(AccessibilityError) in try raw.text(in: range.value(on: self)) }.flatMap(\.self)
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
        try value(attribute, passing: marker).flatMap { raw throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue().offset }
    }

    // --- [CONTENT]

    package func fullText() throws(AccessibilityError) -> String? { try unprotected { () throws(AccessibilityError) in try documentText(using: fullTextMarkerRange) }.flatMap(\.self) }

    func documentText(using coverage: () throws(AccessibilityError) -> AXTextMarkerRange?) throws(AccessibilityError) -> String? {
        let native = try rawAttribute(.value)
        let direct = (native as? String) ?? native.flatMap(CFAttributedString.decode).map { CFAttributedStringGetString($0) as String }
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

    func text(in range: AXTextMarkerRange) throws(AccessibilityError) -> String? { try text(.stringForTextMarkerRange, styled: .attributedStringForTextMarkerRange, passing: range) }

    private func text(
        _ plain: NSAccessibility.ParameterizedAttribute, styled: NSAccessibility.ParameterizedAttribute, passing range: CFTypeRef, length: Int? = nil
    ) throws(AccessibilityError) -> String? {
        switch try projectedValue(plain, passing: range, decoding: { $0 as? String }) {
        case let string? where length == nil || string.utf16.count == length: string
        case let partial: try projectedValue(styled, passing: range, decoding: { CFAttributedString.decode($0).map { CFAttributedStringGetString($0) as String } }) ?? partial
        }
    }
}

extension AttributeCodec where Value == Int { fileprivate static var position: Self { Self(decoding: { value, _ throws(AccessibilityError) in try value.offset.required(or: .absent) }) } }

extension Element.Names {
    public var startTextMarker: Attribute<TextMarker> { .init(.startTextMarker) }
    public var endTextMarker: Attribute<TextMarker> { .init(.endTextMarker) }
    public var selectedTextMarkerRange: Attribute<TextMarkerRange> { .init(.selectedTextMarkerRange) }
    public var markedTextMarkerRange: Attribute<TextMarkerRange> { .init(.markedTextMarkerRange) }

    // --- [PROJECTIONS]

    public var attributedStringForMarkerRange: ParameterizedAttribute<TextMarkerRange, AttributedText<Element>> { .init(.attributedStringForTextMarkerRange) }
    public var boundsForMarkerRange: ParameterizedAttribute<TextMarkerRange, CGRect> { .init(.boundsForTextMarkerRange) }
    public var elementForMarker: ParameterizedAttribute<TextMarker, Element> { .init(.init(rawValue: kAXUIElementForTextMarkerParameterizedAttribute)) }
    public var indexForMarker: ParameterizedAttribute<TextMarker, Int> { .init(.indexForTextMarker, input: .standard, output: .position) }
    public var isMarkerValid: ParameterizedAttribute<TextMarker, Bool> { .init(.init(rawValue: kAXTextMarkerIsValidParameterizedAttribute)) }
    public var lengthForMarkerRange: ParameterizedAttribute<TextMarkerRange, Int> { .init(.lengthForTextMarkerRange, input: .standard, output: .index) }
    public var lineForMarker: ParameterizedAttribute<TextMarker, Int> { .init(.lineForTextMarker, input: .standard, output: .position) }
    public var markerForIndex: ParameterizedAttribute<Int, TextMarker> { .init(.textMarkerForIndex, input: .index, output: .standard) }
    public var markerForPosition: ParameterizedAttribute<CGPoint, TextMarker> { .init(.init(rawValue: kAXTextMarkerForPositionParameterizedAttribute)) }
    public var markerRangeForElement: ParameterizedAttribute<Element, TextMarkerRange> { .init(.textMarkerRangeForUIElement, requiresPeer: true) }
    public var markerRangeForLine: ParameterizedAttribute<Int, TextMarkerRange> { .init(.textMarkerRangeForLine, input: .index, output: .standard) }

    public var rangeForUnorderedMarkers: ParameterizedAttribute<(TextMarker, TextMarker), TextMarkerRange> {
        .init(
            .init(rawValue: kAXTextMarkerRangeForUnorderedTextMarkersParameterizedAttribute),
            input: .init(encoding: { endpoints, receiver throws(AccessibilityError) in try [TextMarker].attributeCodec.encode([endpoints.0, endpoints.1], receiver) }), output: .standard)
    }

    public var stringForMarkerRange: ParameterizedAttribute<TextMarkerRange, String> { .init(.stringForTextMarkerRange) }

    // --- [NAVIGATION]

    public func marker(moving direction: NSAccessibilityCustomRotor.SearchDirection, by unit: TextMarker.Unit) -> ParameterizedAttribute<TextMarker, TextMarker> {
        let (next, previous) =
            switch unit {
            case .character: (kAXNextTextMarkerForTextMarkerParameterizedAttribute, kAXPreviousTextMarkerForTextMarkerParameterizedAttribute)
            case .word: (kAXNextWordEndTextMarkerForTextMarkerParameterizedAttribute, kAXPreviousWordStartTextMarkerForTextMarkerParameterizedAttribute)
            case .line: (kAXNextLineEndTextMarkerForTextMarkerParameterizedAttribute, kAXPreviousLineStartTextMarkerForTextMarkerParameterizedAttribute)
            case .sentence: (kAXNextSentenceEndTextMarkerForTextMarkerParameterizedAttribute, kAXPreviousSentenceStartTextMarkerForTextMarkerParameterizedAttribute)
            case .paragraph: (kAXNextParagraphEndTextMarkerForTextMarkerParameterizedAttribute, kAXPreviousParagraphStartTextMarkerForTextMarkerParameterizedAttribute)
            }
        return .init(.init(rawValue: direction == .next ? next : previous))
    }

    public func markerRange(enclosing unit: TextMarker.Enclosure) -> ParameterizedAttribute<TextMarker, TextMarkerRange> {
        let name =
            switch unit {
            case .word(.left): kAXLeftWordTextMarkerRangeForTextMarkerParameterizedAttribute
            case .word(.right): kAXRightWordTextMarkerRangeForTextMarkerParameterizedAttribute
            case .line(.left?): kAXLeftLineTextMarkerRangeForTextMarkerParameterizedAttribute
            case .line(.right?): kAXRightLineTextMarkerRangeForTextMarkerParameterizedAttribute
            case .line(nil): kAXLineTextMarkerRangeForTextMarkerParameterizedAttribute
            case .sentence: kAXSentenceTextMarkerRangeForTextMarkerParameterizedAttribute
            case .paragraph: kAXParagraphTextMarkerRangeForTextMarkerParameterizedAttribute
            case .style: kAXStyleTextMarkerRangeForTextMarkerParameterizedAttribute
            }
        return .init(.init(rawValue: name))
    }
}
