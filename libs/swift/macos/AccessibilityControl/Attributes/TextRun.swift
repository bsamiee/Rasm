internal import Algorithms
public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TextRange: Codable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    package init(_ range: Range<Int>) { self.init(location: range.lowerBound, length: range.count) }
}

@MemberwiseInit(.public) public struct TextRun<Reference: Hashable & Sendable>: Hashable, Sendable {
    public let range: Range<Int>
    public let text: String
    public let attributes: [NSAttributedString.Key: AttributeValue<Reference>]
    public let frame: CGRect?

    public func map<Other: Hashable & Sendable, Failure: Error>(_ transform: (Reference) throws(Failure) -> Other) throws(Failure) -> TextRun<Other> {
        try .init(range: range, text: text, attributes: attributes.mapValues { value throws(Failure) in try value.map(transform) }, frame: frame)
    }

    public func resolving<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> TextRun<Other> {
        .init(range: range, text: text, attributes: attributes.mapValues { $0.resolving(transform) }, frame: frame)
    }
}

extension TextRun: Encodable where Reference: Encodable {
    private enum CodingKeys: String, CodingKey { case range, text, attributes, frame }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(TextRange(range), forKey: .range)
        try container.encode(text, forKey: .text)
        try container.encode(attributes.stringKeys, forKey: .attributes)
        try container.encodeIfPresent(frame, forKey: .frame)
    }
}

private struct TextSlice {
    let styled: AttributedText<AXElementHandle>
    let window: Range<Int>
    let markers: (range: AXTextMarkerRange, offsets: Range<Int>)?

    init(_ content: AttributedText<AXElementHandle>, in span: Range<Int>?, through range: AXTextMarkerRange? = nil) throws(AccessibilityError) {
        let window = try AttributeValue<AXElementHandle>.range(location: span?.lowerBound ?? 0, length: content.text.utf16.count).characterRange.required()
        try AccessibilityError.require(span.map { window.upperBound <= $0.upperBound } ?? true, .init(.notEnoughPrecision))
        (styled, self.window, markers) = (content, window, range.map { ($0, span ?? window) })
    }

    func pieces(startingLinesAt starts: [Int], splittingBy selected: Set<NSAttributedString.Key>?) -> [(range: Range<Int>, attributes: [NSAttributedString.Key: AttributeValue<AXElementHandle>])] {
        let origin = window.lowerBound
        let key = NSAttributedString.Key.accessibilityAnnotationTextAttribute
        let runs = styled.runs.map { run in (range: run.range, fields: run.attributes.filter { selected?.contains($0.key) != false }) }
        return runs.chunked { first, next in first.range.upperBound == next.range.lowerBound && first.fields == next.fields }.flatMap { chunk in
            let run = (range: chunk[chunk.startIndex].range.lowerBound..<chunk[chunk.index(before: chunk.endIndex)].range.upperBound, attributes: chunk[chunk.startIndex].fields)
            let span = (origin + run.range.lowerBound)..<(origin + run.range.upperBound)
            let first = starts.partitioningIndex { $0 > span.lowerBound }
            let last = starts.partitioningIndex { $0 >= span.upperBound }
            let annotations = (run.attributes[key]?.list ?? []).map { annotation in (value: annotation, position: annotation.record?[NSAccessibility.AnnotationAttributeKey.location.rawValue]?.integer)
            }
            func attributes(for piece: Range<Int>) -> [NSAttributedString.Key: AttributeValue<AXElementHandle>] {
                let kept = annotations.filter { annotation in
                    switch annotation.position {
                    case NSAccessibilityAnnotationPosition.start.rawValue?: piece.lowerBound == span.lowerBound
                    case NSAccessibilityAnnotationPosition.end.rawValue?: piece.upperBound == span.upperBound
                    default: true
                    }
                }
                switch kept.count {
                case annotations.count: return run.attributes
                default:
                    var fields = run.attributes
                    fields[key] = kept.isEmpty ? nil : .list(values: kept.map(\.value))
                    return fields
                }
            }
            let boundaries = chain(chain(CollectionOfOne(span.lowerBound), starts[first..<last]), CollectionOfOne(span.upperBound))
            return boundaries.adjacentPairs().lazy.map { start, end in (range: start..<end, attributes: attributes(for: start..<end)) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func textRuns(
        in range: TextRangeAnchor? = nil, splittingBy attributes: Set<NSAttributedString.Key>? = nil, includesBounds: Bool = true
    ) async throws(AccessibilityError) -> [TextRun<Element>] {
        try await access { target throws(AccessibilityError) in
            let runs = try target.textRuns(in: range?.offsets(on: self), splittingBy: attributes, includesBounds: includesBounds)
            let references = OrderedSet(runs.lazy.flatMap { $0.attributes.values }.flatMap(\.references))
            let captured = bindings(for: references)
            return try runs.map { run throws(AccessibilityError) in try run.map { reference throws(AccessibilityError) in try captured[reference].required(or: .notOpen).get() } }
        }
    }
}

extension AXUIElement {
    fileprivate func textRuns(in requested: Range<Int>?, splittingBy attributes: Set<NSAttributedString.Key>?, includesBounds: Bool) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        try AccessibilityError.require(requested.map { AttributeValue<AXElementHandle>.characterRange($0) != .malformed } ?? true, .init(.illegalArgument))
        return try unprotected { () throws(AccessibilityError) in requested?.isEmpty == true ? [] : try runs(in: requested, splittingBy: attributes, includingBounds: includesBounds) } ?? []
    }

    private func runs(in requested: Range<Int>?, splittingBy attributes: Set<NSAttributedString.Key>?, includingBounds: Bool) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        let offered = try parameterizedAttributes()
        func offers(_ names: NSAccessibility.ParameterizedAttribute...) -> Bool { offered.isSuperset(of: names) }
        let metadata: Attributes? =
            switch requested {
            case .some: nil
            case nil: try self.attributes([.visibleCharacterRange, .numberOfCharacters]).answered()
            }
        let hint = try metadata?.value(.visibleCharacterRange)?.characterRange.required()
        lazy var count = Result { () throws(AccessibilityError) -> Int? in
            switch metadata {
            case let read?: try read.value(.numberOfCharacters)?.index.required()
            case nil: try value(.numberOfCharacters)?.index.required()
            }
        }
        lazy var whole = Result { () throws(AccessibilityError) in offers(.textMarkerRangeForUIElement) ? try fullTextMarkerRange() : nil }
        lazy var extent = Result { () throws(AccessibilityError) in offers(.indexForTextMarker) ? try whole.get().flatMap(indices(of:)) : nil }
        let converts = offers(.indexForTextMarker, .textMarkerForIndex)
        func markers(for span: Range<Int>, in range: AXTextMarkerRange, at document: Range<Int>?) throws(AccessibilityError) -> AXTextMarkerRange? {
            switch document {
            case let document? where span == 0..<document.count || converts && span.upperBound <= document.count: try exactMarkerRange(for: span, in: range, at: document)
            case nil where span.lowerBound == 0 && offers(.lengthForTextMarkerRange): try projectedValue(.lengthForTextMarkerRange, passing: range, projecting: \.index) == span.count ? range : nil
            default: nil
            }
        }

        func hasText() throws(AccessibilityError) -> Bool {
            switch try count.get() {
            case let count? where count > 0: true
            default: try value(.value)?.string?.isEmpty == false
            }
        }
        let readsMarkers = offers(.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange)
        let understated: Bool =
            switch hint {
            case let hint? where hint.isEmpty && readsMarkers: try hasText()
            default: false
            }
        let slice = understated ? nil : hint ?? requested
        func opening(_ length: Int) -> Range<Int>? { length > 0 || !understated ? 0..<length : nil }
        let window: Range<Int>? =
            switch slice {
            case let slice?: slice
            case nil: try count.get().flatMap(opening)
            }
        let indexed = try window.flatMap { range throws(AccessibilityError) -> AttributedText<AXElementHandle>? in
            range.isEmpty || !offers(.attributedStringForRange)
                ? nil : try projectedValue(.attributedStringForRange, passing: AttributeValue<AXElementHandle>.characterRange(range).encoded(), projecting: \.attributedText)
        }
        func marked(_ range: AXTextMarkerRange) throws(AccessibilityError) -> TextSlice? {
            let document: Range<Int>? = try slice.flatMap { _ throws(AccessibilityError) in try extent.get() }
            let isInside =
                switch (requested, document) {
                case (let bounds?, let document?): bounds.upperBound <= document.count
                case (nil, _), (_, nil): true
                }
            try AccessibilityError.require(isInside, .init(.illegalArgument))
            let span: Range<Int>? =
                switch (slice, document) {
                case (let slice?, let document?): slice.clamped(to: 0..<document.count)
                case (let slice, _): slice
                }
            let selection: AXTextMarkerRange? =
                switch span {
                case nil: range
                case let span? where !span.isEmpty: try markers(for: span, in: range, at: document)
                default: nil
                }
            return try selection.flatMap { selection throws(AccessibilityError) in
                try projectedValue(.attributedStringForTextMarkerRange, passing: selection, projecting: \.attributedText).map { styled throws(AccessibilityError) in
                    try TextSlice(styled, in: span, through: selection)
                }
            }
        }
        let extract: TextSlice? =
            switch (indexed, window) {
            case (let styled?, _): try TextSlice(styled, in: window)
            case (_, let span?) where span.isEmpty: nil
            default: offers(.attributedStringForTextMarkerRange) ? try whole.get().flatMap(marked) : nil
            }
        return try extract.map { read throws(AccessibilityError) -> [TextRun<AXElementHandle>] in
            let window = read.window
            lazy var shared = Result { () throws(AccessibilityError) -> Range<Int>? in
                let length = try count.get()
                return try extent.get().flatMap { $0.count == length ? $0 : nil }
            }
            func markerExtent() throws(AccessibilityError) -> Range<Int>? { try read.markers == nil ? shared.get() : extent.get() }
            func usesIndices() throws(AccessibilityError) -> Bool { read.markers == nil ? true : try shared.get() != nil }
            let document = window.count > 1 && converts && offers(.lineForTextMarker, .textMarkerRangeForLine) ? try markerExtent() : nil
            let marked = try document.flatMap { span throws(AccessibilityError) in window.upperBound <= span.count ? try markedLineStarts(in: window, at: span) : nil }
            let indexed = marked == nil && window.count > 1 && offers(.lineForIndex, .rangeForLine) ? try usesIndices() : false
            let starts = indexed ? try indexedLineStarts(in: window) : marked

            func covering(_ piece: Range<Int>) throws(AccessibilityError) -> AXTextMarkerRange? {
                switch read.markers {
                case let held? where held.offsets == piece: return held.range
                default:
                    let document = try markerExtent()
                    let range = document == nil ? nil : try whole.get()
                    do throws(AccessibilityError) { return try range.flatMap { whole throws(AccessibilityError) in try markers(for: piece, in: whole, at: document) } } catch
                        where error == .init(.notEnoughPrecision)
                    { return nil }
                }
            }
            func frame(of piece: Range<Int>) throws(AccessibilityError) -> CGRect? {
                let range = offers(.boundsForTextMarkerRange) ? try covering(piece) : nil
                let frame = try range.flatMap { range throws(AccessibilityError) in try bounds(.boundsForTextMarkerRange, passing: range) }
                let indexed = frame == nil && offers(.boundsForRange) ? try usesIndices() : false
                return indexed ? try bounds(.boundsForRange, passing: AttributeValue<AXElementHandle>.characterRange(piece).encoded()) : frame
            }
            let text = read.styled.text.utf16
            return try read.pieces(startingLinesAt: starts ?? [], splittingBy: attributes).map { piece throws(AccessibilityError) in
                let start = text.index(text.startIndex, offsetBy: piece.range.lowerBound - window.lowerBound)
                let content = String(decoding: text[start..<text.index(start, offsetBy: piece.range.count)], as: UTF16.self)
                return TextRun(range: piece.range, text: content, attributes: piece.attributes, frame: includingBounds ? try frame(of: piece.range) : nil)
            }
        } ?? []
    }

    private func bounds(_ name: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) -> CGRect? {
        try projectedValue(name, passing: parameter, projecting: \.rect).flatMap { $0.isEmpty ? nil : $0 }
    }

    // --- [LINES]

    private func markedLineStarts(in window: Range<Int>, at document: Range<Int>) throws(AccessibilityError) -> [Int]? {
        try lineStarts(
            in: window,
            lineAt: { offset throws(AccessibilityError) in
                try marker(at: offset, relativeTo: document.lowerBound).flatMap { marker throws(AccessibilityError) in try index(of: marker, using: .lineForTextMarker) }
            },
            startOf: { line throws(AccessibilityError) in
                try projectedValue(.textMarkerRangeForLine, passing: line as NSNumber, decoding: AXTextMarkerRange.decode).flatMap { markers throws(AccessibilityError) in
                    try index(of: AXTextMarkerRangeCopyStartMarker(markers)).map { $0 - document.lowerBound }
                }
            })
    }

    private func indexedLineStarts(in window: Range<Int>) throws(AccessibilityError) -> [Int]? {
        try lineStarts(
            in: window, lineAt: { index throws(AccessibilityError) in try projectedValue(.lineForIndex, passing: index as NSNumber, projecting: \.index) },
            startOf: { line throws(AccessibilityError) in try projectedValue(.rangeForLine, passing: line as NSNumber, projecting: \.characterRange?.lowerBound) })
    }

    private func lineStarts(in range: Range<Int>, lineAt: (Int) throws(AccessibilityError) -> Int?, startOf: (Int) throws(AccessibilityError) -> Int?) throws(AccessibilityError) -> [Int]? {
        let lines: Range<Int>? = try lineAt(range.lowerBound).flatMap { first throws(AccessibilityError) in
            try lineAt(range.upperBound - 1).flatMap { last in last >= first && last - first < range.count ? (first + 1)..<(last + 1) : nil }
        }
        return try lines.flatMap { lines throws(AccessibilityError) in
            let starts = try lines.map(startOf).compactMap(\.self)
            let ordered = starts.adjacentPairs().allSatisfy { previous, next in previous < next }
            return starts.count == lines.count && starts.first != range.lowerBound && starts.allSatisfy(range.contains) && ordered ? starts : nil
        }
    }
}
