internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Processes

// --- [VALUES] --------------------------------------------------------------------------

extension NSAccessibility.Attribute {
    public static let endTextMarker = Self(rawValue: kAXEndTextMarkerAttribute)
    public static let markedTextMarkerRange = Self(rawValue: kAXTextInputMarkedTextMarkerRangeAttribute)
    public static let startTextMarker = Self(rawValue: kAXStartTextMarkerAttribute)
}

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
        switch target {
        case owner: value
        default: throw .notOpen
        }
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

public struct TextRun<Reference: Hashable & Sendable>: Hashable, Sendable {
    public let range: Range<Int>
    public let text: String
    public let attributes: [String: AttributeValue<Reference>]
    public let frame: CGRect?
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

    package func textMarkerRange(for attribute: NSAccessibility.Attribute = .selectedTextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.rawAttribute(attribute).map { value throws(AccessibilityError) in try TextMarkerRange(reading: value, on: self) }
    }

    package func textMarkerRange(for offsets: Range<Int>, on raw: AXUIElement) throws(AccessibilityError) -> TextMarkerRange? {
        try raw.fullTextMarkerRange().flatMap { whole throws(AccessibilityError) in
            switch try raw.indices(of: whole) {
            case let extent? where offsets.lowerBound >= 0 && offsets.upperBound <= extent.count:
                try raw.exactMarkerRange(for: offsets, in: whole, at: extent).map { TextMarkerRange(owner: self, value: $0) }
            case .some: throw .init(.illegalArgument, process: process?.pid)
            case nil: nil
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

    package func select(_ range: TextMarkerRange, on raw: AXUIElement) throws(AccessibilityError) {
        try raw.writeAttribute(.selectedTextMarkerRange, value: range.value(on: self)).check(process: raw.process, call: .action)
    }

    public func textRuns(
        in range: Range<Int>? = nil, includesBounds: Bool = true, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [TextRun<Element>] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in
            let text = try target.textRuns(in: range, includesBounds: includesBounds)
            return try text.map { run throws(AccessibilityError) in
                let attributes = try run.attributes.mapValues(client.bind)
                return TextRun<Element>(range: run.range, text: run.text, attributes: attributes, frame: run.frame)
            }
        }
    }
}

extension AXUIElement {

    // --- [TEXT_CONTENT]

    package func isTextProtected() throws(AccessibilityError) -> Bool {
        try attributes(contentProtectionAttributes.elements, required: Set(contentProtectionAttributes), until: ProcessRequests.deadline).isProtected()
    }

    package func unprotected<Value>(call: AccessibilityCall = .read, _ operation: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value? {
        switch try isTextProtected() {
        case true: return nil
        case false:
            let value = try operation()
            return switch call {
            case .read where try isTextProtected(): nil
            default: .some(value)
            }
        }
    }

    package func textViaMarkers() throws(AccessibilityError) -> String? {
        try unprotected { () throws(AccessibilityError) in try fullTextMarkerRange().flatMap(text(in:)) }.flatMap(\.self)
    }

    fileprivate func text(in range: AXTextMarkerRange) throws(AccessibilityError) -> String? { try projectedValue(.stringForTextMarkerRange, passing: range, projecting: \.text) }

    // --- [ATTRIBUTED_TEXT]

    package func textRuns(in requested: Range<Int>? = nil, includesBounds: Bool = true) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        try unprotected { () throws(AccessibilityError) in try attributedRuns(in: requested, includesBounds: includesBounds) } ?? []
    }

    private func attributedRuns(in requested: Range<Int>?, includesBounds: Bool) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        let metadata: Attributes? =
            switch requested {
            case .some: nil
            case nil: try attributes([.visibleCharacterRange, .numberOfCharacters], until: ProcessRequests.deadline).answered()
            }
        lazy var characterCount = Result { () throws(AccessibilityError) -> Int? in
            let count: AttributeValue<AXElementHandle>? =
                switch metadata {
                case let read?: try read.value(.numberOfCharacters)
                case nil: try value(.numberOfCharacters)
                }
            return try count.map { value throws(AccessibilityError) in try value.index.required() }
        }
        let visible = try metadata?.value(.visibleCharacterRange).map { value throws(AccessibilityError) in try value.characterRange.required() } ?? requested
        let offsets: Range<Int>? =
            switch visible {
            case let range?: range
            case nil: try characterCount.get().map { 0..<$0 }
            }
        let encoded = try offsets.map(Self.encoded)
        let available: Set<NSAccessibility.ParameterizedAttribute> =
            switch offsets {
            case let range? where range.isEmpty: []
            default: try parameterizedAttributes()
            }
        let indexed: AttributedText<AXElementHandle>? =
            switch encoded {
            case let parameter? where available.contains(.attributedStringForRange): try projectedValue(.attributedStringForRange, passing: parameter, projecting: \.attributedText)
            default: nil
            }
        let convertsMarkers = available.isSuperset(of: [.indexForTextMarker, .textMarkerForIndex])
        lazy var whole = Result { () throws(AccessibilityError) -> AXTextMarkerRange? in
            switch available.contains(.textMarkerRangeForUIElement) {
            case true: try fullTextMarkerRange()
            case false: nil
            }
        }
        lazy var documentRange = Result { () throws(AccessibilityError) -> Range<Int>? in
            switch available.contains(.indexForTextMarker) {
            case true: try whole.get().flatMap(self.indices(of:))
            case false: nil
            }
        }
        let source: (styled: AttributedText<AXElementHandle>, span: Range<Int>?, markers: AXTextMarkerRange?)? =
            switch (indexed, offsets) {
            case (let text?, let range?): (text, range, nil)
            case (nil, _) where available.contains(.attributedStringForTextMarkerRange):
                try whole.get().flatMap { full throws(AccessibilityError) in
                    switch visible {
                    case nil:
                        return try projectedValue(.attributedStringForTextMarkerRange, passing: full, projecting: \.attributedText).map { ($0, nil, full) }
                    case let range?:
                        let indices = try documentRange.get()
                        let span = indices.map { range.clamped(to: 0..<$0.count) } ?? range
                        let length = Element.names.lengthForMarkerRange.name
                        let acquired: AXTextMarkerRange? =
                            switch (indices, span) {
                            case (_, let span) where span.isEmpty: nil
                            case (let indices?, _) where span == 0..<indices.count: full
                            case (let indices?, _) where convertsMarkers: try exactMarkerRange(for: span, in: full, at: indices)
                            case (nil, _) where span.lowerBound == 0 && available.contains(length):
                                switch try projectedValue(length, passing: full, projecting: \.index) {
                                case span.count?: full
                                default: nil
                                }
                            default: nil
                            }
                        return try acquired.flatMap { clipped throws(AccessibilityError) in
                            try projectedValue(.attributedStringForTextMarkerRange, passing: clipped, projecting: \.attributedText).map { ($0, span, clipped) }
                        }
                    }
                }
            default: nil
            }
        return try source.map { source throws(AccessibilityError) in
            let styled = source.styled
            let text = styled.text as NSString
            let origin = source.span?.lowerBound ?? 0
            let window = try AttributeValue<AXElementHandle>.range(location: origin, length: text.length).characterRange.required()
            switch source.span {
            case let span? where window.upperBound > span.upperBound: throw .init(.notEnoughPrecision, process: process)
            default: break
            }
            let markerLine = Element.names.lineForMarker.name
            let lineMarkers = Element.names.markerRangeForLine.name
            lazy var matchingCoordinates = Result { () throws(AccessibilityError) -> Range<Int>? in
                switch try documentRange.get() {
                case let indices? where try characterCount.available().flatMap(\.self) == indices.count: indices
                default: nil
                }
            }
            lazy var markerCoordinates = Result { () throws(AccessibilityError) -> Range<Int>? in
                switch source.markers {
                case .some: try documentRange.get()
                case nil: try matchingCoordinates.get()
                }
            }
            let lineIndices: Range<Int>? =
                switch window.count > 1 && convertsMarkers && available.isSuperset(of: [markerLine, lineMarkers]) {
                case true: try markerCoordinates.get()
                case false: nil
                }
            let markerStarts: [Int]? =
                switch lineIndices {
                case let indices? where window.upperBound <= indices.count:
                    try lineStarts(
                        in: window,
                        lineAt: { offset throws(AccessibilityError) in
                            try marker(at: offset, relativeTo: indices.lowerBound).flatMap { marker throws(AccessibilityError) in try index(of: marker, using: markerLine) }
                        },
                        startOf: { line throws(AccessibilityError) in
                            try projectedValue(lineMarkers, passing: line as NSNumber, decoding: AXTextMarkerRange.decode).flatMap { markers throws(AccessibilityError) in
                                try index(of: AXTextMarkerRangeCopyStartMarker(markers)).map { $0 - indices.lowerBound }
                            }
                        })
                default: nil
                }
            let starts: [Int] =
                switch markerStarts {
                case let starts?: starts
                case nil where window.count > 1 && available.isSuperset(of: [.lineForIndex, .rangeForLine]):
                    switch source.markers {
                    case .some where try matchingCoordinates.get() == nil: []
                    default:
                        try lineStarts(
                            in: window, lineAt: { index throws(AccessibilityError) in try projectedValue(.lineForIndex, passing: index as NSNumber, projecting: \.index) },
                            startOf: { line throws(AccessibilityError) in try projectedValue(.rangeForLine, passing: line as NSNumber, projecting: \.characterRange?.lowerBound) }) ?? []
                    }
                case nil: []
                }
            let markerBounds = Element.names.boundsForMarkerRange.name
            func markers(for span: Range<Int>) throws(AccessibilityError) -> AXTextMarkerRange? {
                switch source.markers {
                case let clipped? where span == (source.span ?? window): return clipped
                default:
                    return try whole.get().flatMap { whole throws(AccessibilityError) in
                        switch try markerCoordinates.get() {
                        case let indices? where span == 0..<indices.count: return whole
                        case let indices? where convertsMarkers && span.upperBound <= indices.count:
                            do throws(AccessibilityError) { return try exactMarkerRange(for: span, in: whole, at: indices) } catch where error.cause == .accessibility(AccessibilityStatus(.notEnoughPrecision)) {
                                return nil
                            }
                        default: return nil
                        }
                    }
                }
            }

            return try runs(styled, text: text, origin: origin, window: window, lineStarts: starts) { piece throws(AccessibilityError) in
                let markerFrame: CGRect? =
                    switch includesBounds && available.contains(markerBounds) {
                    case true: try markers(for: piece).flatMap { range throws(AccessibilityError) in try bounds(markerBounds, passing: range) }
                    case false: nil
                    }
                return switch markerFrame {
                case nil where includesBounds && available.contains(.boundsForRange):
                    switch source.markers {
                    case .some where try matchingCoordinates.get() == nil: nil
                    default: try bounds(.boundsForRange, passing: Self.encoded(piece))
                    }
                default: markerFrame
                }
            }
        } ?? []
    }

    private func bounds(_ name: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) -> CGRect? {
        switch try projectedValue(name, passing: parameter, projecting: \.rect) {
        case let frame? where !frame.isEmpty: frame
        default: nil
        }
    }

    private func runs(
        _ styled: AttributedText<AXElementHandle>, text: NSString, origin: Int, window: Range<Int>, lineStarts: [Int], frame: (Range<Int>) throws(AccessibilityError) -> CGRect?
    ) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        let local = (window.lowerBound - origin)..<(window.upperBound - origin)
        let segments = try styled.runs.filter { $0.range.overlaps(local) }.map { run throws(AccessibilityError) -> [TextRun<AXElementHandle>] in
            let range = run.range.clamped(to: local)
            let span = (origin + range.lowerBound)..<(origin + range.upperBound)
            let first = lineStarts.partitioningIndex { $0 > span.lowerBound }
            let last = lineStarts.partitioningIndex { $0 >= span.upperBound }
            let cuts = chain(chain([span.lowerBound], lineStarts[first..<last]), [span.upperBound])
            return try cuts.adjacentPairs().map { pair throws(AccessibilityError) in
                let piece = pair.0..<pair.1
                let local = NSRange(location: piece.lowerBound - origin, length: piece.count)
                return TextRun(range: piece, text: text.substring(with: local), attributes: run.attributes, frame: try frame(piece))
            }
        }
        return Array(segments.joined())
    }

    private func lineStarts(in range: Range<Int>, lineAt: (Int) throws(AccessibilityError) -> Int?, startOf: (Int) throws(AccessibilityError) -> Int?) throws(AccessibilityError) -> [Int]? {
        let lines: Range<Int>? = try lineAt(range.lowerBound).flatMap { first throws(AccessibilityError) in
            switch try lineAt(range.upperBound - 1) {
            case let last? where last >= first && last - first < range.count: (first + 1)..<(last + 1)
            default: nil
            }
        }
        return try lines.flatMap { lines throws(AccessibilityError) in
            let starts = try lines.map(startOf).compactMap(\.self)
            let ordered = starts.adjacentPairs().allSatisfy { previous, next in previous < next }
            return switch starts.count == lines.count && starts.first != range.lowerBound && starts.allSatisfy(range.contains) && ordered {
            case true: starts
            case false: nil
            }
        }
    }

    // --- [MARKER_RANGES]

    fileprivate func fullTextMarkerRange() throws(AccessibilityError) -> AXTextMarkerRange? { try projectedValue(.textMarkerRangeForUIElement, passing: self, decoding: AXTextMarkerRange.decode) }

    fileprivate func exactMarkerRange(for offsets: Range<Int>, in whole: AXTextMarkerRange, at indices: Range<Int>) throws(AccessibilityError) -> AXTextMarkerRange? {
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
                switch offsets.isEmpty {
                case true: AXTextMarkerRangeCreate(nil, start, start)
                case false: try endpoint(offsets.upperBound).map { AXTextMarkerRangeCreate(nil, start, $0) }
                }
            }
            return try range.map { range throws(AccessibilityError) in
                switch try self.indices(of: range) {
                case let span? where span.lowerBound == indices.lowerBound + offsets.lowerBound && span.count == offsets.count: range
                default: throw .init(.notEnoughPrecision, process: process)
                }
            }
        }
    }

    fileprivate func indices(of markers: AXTextMarkerRange) throws(AccessibilityError) -> Range<Int>? {
        try index(of: AXTextMarkerRangeCopyStartMarker(markers)).flatMap { start throws(AccessibilityError) in
            switch try index(of: AXTextMarkerRangeCopyEndMarker(markers)) {
            case let end? where start <= end: start..<end
            case .some: throw .malformed
            case nil: nil
            }
        }
    }

    private func marker(at offset: Int, relativeTo origin: Int) throws(AccessibilityError) -> AXTextMarker? {
        switch origin.addingReportingOverflow(offset) {
        case (let index, false) where (0..<NSNotFound).contains(index): try projectedValue(.textMarkerForIndex, passing: index as NSNumber, decoding: AXTextMarker.decode)
        default: throw .init(.illegalArgument, process: process)
        }
    }

    private func index(of marker: AXTextMarker, using attribute: NSAccessibility.ParameterizedAttribute = .indexForTextMarker) throws(AccessibilityError) -> Int? {
        try value(attribute, passing: marker).flatMap { raw throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue(process: process).markerIndex }
    }

    // --- [PARAMETERS]

    private static func encoded(_ range: Range<Int>) throws(AccessibilityError) -> CFTypeRef {
        try AttributeValue<AXElementHandle>.characterRange(range).accessibility.required(or: .init(.illegalArgument))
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
            decoding: { raw, receiver throws(AccessibilityError) in try AttributeValue.observe(raw).requiredValue(process: receiver.process?.pid).markerIndex.required(or: .absent) })
    }

    fileprivate init(_ name: String, decoding project: @escaping @Sendable (AttributeValue<Element>) -> Value?) {
        self.init(
            .init(rawValue: name), encoding: { input, receiver throws(AccessibilityError) in try input.value(on: receiver) },
            decoding: { value, receiver throws(AccessibilityError) in
                let decoded = try AttributeValue.observe(value).requiredValue(process: receiver.process?.pid)
                return try project(receiver.client.bind(decoded)).required()
            })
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
