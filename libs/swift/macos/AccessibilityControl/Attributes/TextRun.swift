internal import Algorithms
public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TextRange: Codable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    package init(_ range: Range<Int>) { self.init(location: range.lowerBound, length: range.count) }
}

@MemberwiseInit(.package) public struct TextRun<Reference: Hashable & Sendable>: Hashable, Sendable {
    public let range: Range<Int>
    public let text: String
    public let attributes: [String: AttributeValue<Reference>]
    public let frame: CGRect?

    package func resolving<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> TextRun<Other> {
        .init(range: range, text: text, attributes: attributes.mapValues { $0.resolving(transform) }, frame: frame)
    }
}

extension TextRun: Encodable where Reference: Encodable {
    private enum CodingKeys: String, CodingKey { case range, text, attributes, frame }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(TextRange(range), forKey: .range)
        try container.encode(text, forKey: .text)
        try container.encode(attributes, forKey: .attributes)
        try container.encodeIfPresent(frame, forKey: .frame)
    }
}

private struct RunAttributes {
    private let range: Range<Int>
    private let shared: [String: AttributeValue<AXElementHandle>]
    private let annotations: [(value: AttributeValue<AXElementHandle>, position: Int?)]

    init(_ attributes: [String: AttributeValue<AXElementHandle>], over range: Range<Int>) {
        (self.range, shared) = (range, attributes)
        annotations = (attributes[NSAttributedString.Key.accessibilityAnnotationTextAttribute.rawValue]?.list ?? []).map { annotation in
            (annotation, annotation.record?[NSAccessibility.AnnotationAttributeKey.location.rawValue]?.integer)
        }
    }

    func clipped(to piece: Range<Int>) -> [String: AttributeValue<AXElementHandle>] {
        let kept = annotations.filter { annotation in
            switch annotation.position {
            case NSAccessibilityAnnotationPosition.start.rawValue?: piece.lowerBound == range.lowerBound
            case NSAccessibilityAnnotationPosition.end.rawValue?: piece.upperBound == range.upperBound
            default: true
            }
        }
        let key = NSAttributedString.Key.accessibilityAnnotationTextAttribute.rawValue
        switch kept.count {
        case annotations.count: return shared
        default:
            var clipped = shared
            clipped[key] = kept.isEmpty ? nil : .list(values: kept.map(\.value))
            return clipped
        }
    }
}

private final class TextReader {
    private struct Extract {
        let styled: AttributedText<AXElementHandle>
        let window: Range<Int>
        let markers: (range: AXTextMarkerRange, offsets: Range<Int>)?
    }

    private let element: AXUIElement
    private let requested: Range<Int>?
    private let offered: Set<NSAccessibility.ParameterizedAttribute>
    private let metadata: AXUIElement.Attributes?

    private lazy var characterCount: Result<Int?, AccessibilityError> = Result { () throws(AccessibilityError) -> Int? in
        let count: AttributeValue<AXElementHandle>? =
            switch metadata {
            case let read?: try read.value(.numberOfCharacters)
            case nil: try element.value(.numberOfCharacters)
            }
        return try count.map { value throws(AccessibilityError) in try value.index.required() }
    }

    private lazy var whole: Result<AXTextMarkerRange?, AccessibilityError> = Result { () throws(AccessibilityError) -> AXTextMarkerRange? in
        offers(.textMarkerRangeForUIElement) ? try element.fullTextMarkerRange() : nil
    }

    private lazy var extent: Result<Range<Int>?, AccessibilityError> = Result { () throws(AccessibilityError) -> Range<Int>? in
        offers(.indexForTextMarker) ? try whole.get().flatMap(element.indices(of:)) : nil
    }

    private lazy var indexedExtent: Result<Range<Int>?, AccessibilityError> = Result { () throws(AccessibilityError) -> Range<Int>? in
        let count = try characterCount.available().flatMap(\.self)
        return try extent.get().flatMap { $0.count == count ? $0 : nil }
    }

    init(_ element: AXUIElement, in requested: Range<Int>?) throws(AccessibilityError) {
        try AccessibilityError.require(requested.map { AttributeValue<AXElementHandle>.characterRange($0) != .malformed } ?? true, .init(.illegalArgument))
        (self.element, self.requested) = (element, requested)
        offered = requested?.isEmpty == true ? [] : try element.parameterizedAttributes()
        metadata = requested == nil ? try element.attributes([.visibleCharacterRange, .numberOfCharacters]).answered() : nil
    }

    private var convertsMarkers: Bool { offers(.indexForTextMarker, .textMarkerForIndex) }

    func runs(includingBounds: Bool) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        try extract().map { extract throws(AccessibilityError) -> [TextRun<AXElementHandle>] in
            let text = extract.styled.text as NSString
            return try pieces(of: extract, startingLinesAt: lineStarts(in: extract)).map { piece throws(AccessibilityError) in
                let content = text.substring(with: NSRange(location: piece.range.lowerBound - extract.window.lowerBound, length: piece.range.count))
                return TextRun(range: piece.range, text: content, attributes: piece.attributes.clipped(to: piece.range), frame: includingBounds ? try frame(of: piece.range, in: extract) : nil)
            }
        } ?? []
    }

    private func offers(_ names: NSAccessibility.ParameterizedAttribute...) -> Bool { offered.isSuperset(of: names) }

    // --- [EXTRACTION]

    private func extract() throws(AccessibilityError) -> Extract? {
        let hint = try metadata?.value(.visibleCharacterRange).map { value throws(AccessibilityError) in try value.characterRange.required() }
        let isUnderstated = hint?.isEmpty == true && offers(.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange) ? try hasText() : false
        let slice = isUnderstated ? nil : hint ?? requested
        let count: Int? = slice == nil ? try characterCount.get() : nil
        let offsets = slice ?? count.flatMap { $0 > 0 || !isUnderstated ? 0..<$0 : nil }
        let indexed = try offsets.flatMap { range throws(AccessibilityError) -> AttributedText<AXElementHandle>? in
            range.isEmpty || !offers(.attributedStringForRange) ? nil : try element.projectedValue(.attributedStringForRange, passing: AXUIElement.encoded(range), projecting: \.attributedText)
        }
        return switch (indexed, offsets) {
        case (let styled?, _): try extract(styled, spanning: offsets)
        case (nil, let range?) where range.isEmpty: nil
        case (nil, _): try offers(.attributedStringForTextMarkerRange) ? markedExtract(of: slice, in: whole.get()) : nil
        }
    }

    private func markedExtract(of slice: Range<Int>?, in whole: AXTextMarkerRange?) throws(AccessibilityError) -> Extract? {
        switch (whole, slice) {
        case (nil, _): return nil
        case (let whole?, nil): return try markedExtract(through: whole, spanning: nil)
        case (let whole?, let range?):
            let document = try extent.get()
            try AccessibilityError.require(requested == nil || document.map { range.upperBound <= $0.count } ?? true, .accessibility(AccessibilityStatus(.illegalArgument)))
            let span = document.map { range.clamped(to: 0..<$0.count) } ?? range
            let markers = span.isEmpty ? nil : try markerRange(of: span, in: whole, at: document)
            return try markers.flatMap { markers throws(AccessibilityError) in try markedExtract(through: markers, spanning: span) }
        }
    }

    private func markedExtract(through markers: AXTextMarkerRange, spanning span: Range<Int>?) throws(AccessibilityError) -> Extract? {
        try element.projectedValue(.attributedStringForTextMarkerRange, passing: markers, projecting: \.attributedText).map { styled throws(AccessibilityError) in
            try extract(styled, spanning: span, through: markers)
        }
    }

    private func extract(_ styled: AttributedText<AXElementHandle>, spanning span: Range<Int>?, through markers: AXTextMarkerRange? = nil) throws(AccessibilityError) -> Extract {
        let window = try AttributeValue<AXElementHandle>.range(location: span?.lowerBound ?? 0, length: styled.text.utf16.count).characterRange.required()
        try AccessibilityError.require(span.map { window.upperBound <= $0.upperBound } ?? true, .accessibility(AccessibilityStatus(.notEnoughPrecision)))
        return Extract(styled: styled, window: window, markers: markers.map { ($0, span ?? window) })
    }

    private func hasText() throws(AccessibilityError) -> Bool {
        switch try characterCount.get() {
        case let count? where count > 0: true
        default: try element.value(.value)?.string?.isEmpty == false
        }
    }

    // --- [COORDINATES]

    private func markerExtent(of extract: Extract) throws(AccessibilityError) -> Range<Int>? { try extract.markers == nil ? indexedExtent.get() : extent.get() }
    private func usesIndices(_ extract: Extract) throws(AccessibilityError) -> Bool { extract.markers == nil ? true : try indexedExtent.get() != nil }

    private func markerRange(of span: Range<Int>, in whole: AXTextMarkerRange, at document: Range<Int>?) throws(AccessibilityError) -> AXTextMarkerRange? {
        switch document {
        case let document? where span == 0..<document.count || convertsMarkers && span.upperBound <= document.count: try element.exactMarkerRange(for: span, in: whole, at: document)
        case nil where span.lowerBound == 0 && offers(.lengthForTextMarkerRange): try element.projectedValue(.lengthForTextMarkerRange, passing: whole, projecting: \.index) == span.count ? whole : nil
        default: nil
        }
    }

    // --- [LINES]

    private func lineStarts(in extract: Extract) throws(AccessibilityError) -> [Int] {
        let (window, isSplittable) = (extract.window, extract.window.count > 1)
        let document = isSplittable && convertsMarkers && offers(.lineForTextMarker, .textMarkerRangeForLine) ? try markerExtent(of: extract) : nil
        let marked = try document.flatMap { document throws(AccessibilityError) -> [Int]? in window.upperBound <= document.count ? try markedLineStarts(in: window, at: document) : nil }
        let isIndexed = marked == nil && isSplittable && offers(.lineForIndex, .rangeForLine) ? try usesIndices(extract) : false
        let starts = isIndexed ? try indexedLineStarts(in: window) : marked
        return starts ?? []
    }

    private func markedLineStarts(in window: Range<Int>, at document: Range<Int>) throws(AccessibilityError) -> [Int]? {
        try lineStarts(
            in: window,
            lineAt: { offset throws(AccessibilityError) in
                try element.marker(at: offset, relativeTo: document.lowerBound).flatMap { marker throws(AccessibilityError) in try element.index(of: marker, using: .lineForTextMarker) }
            },
            startOf: { line throws(AccessibilityError) in
                try element.projectedValue(.textMarkerRangeForLine, passing: line as NSNumber, decoding: AXTextMarkerRange.decode).flatMap { markers throws(AccessibilityError) in
                    try element.index(of: AXTextMarkerRangeCopyStartMarker(markers)).map { $0 - document.lowerBound }
                }
            })
    }

    private func indexedLineStarts(in window: Range<Int>) throws(AccessibilityError) -> [Int]? {
        try lineStarts(
            in: window, lineAt: { index throws(AccessibilityError) in try element.projectedValue(.lineForIndex, passing: index as NSNumber, projecting: \.index) },
            startOf: { line throws(AccessibilityError) in try element.projectedValue(.rangeForLine, passing: line as NSNumber, projecting: \.characterRange?.lowerBound) })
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

    private func pieces(of extract: Extract, startingLinesAt starts: [Int]) -> some Sequence<(range: Range<Int>, attributes: RunAttributes)> {
        let (origin, local) = (extract.window.lowerBound, 0..<extract.window.count)
        return extract.styled.runs.lazy.filter { $0.range.overlaps(local) }.flatMap { run in
            let attributes = RunAttributes(run.attributes, over: (origin + run.range.lowerBound)..<(origin + run.range.upperBound))
            let range = run.range.clamped(to: local)
            let span = (origin + range.lowerBound)..<(origin + range.upperBound)
            let first = starts.partitioningIndex { $0 > span.lowerBound }
            let last = starts.partitioningIndex { $0 >= span.upperBound }
            return chain(chain([span.lowerBound], starts[first..<last]), [span.upperBound]).adjacentPairs().lazy.map { start, end in (range: start..<end, attributes: attributes) }
        }
    }

    // --- [BOUNDS]

    private func frame(of piece: Range<Int>, in extract: Extract) throws(AccessibilityError) -> CGRect? {
        let markers = offers(.boundsForTextMarkerRange) ? try markerRange(covering: piece, in: extract) : nil
        let marked = try markers.flatMap { markers throws(AccessibilityError) in try element.bounds(.boundsForTextMarkerRange, passing: markers) }
        let isIndexed = marked == nil && offers(.boundsForRange) ? try usesIndices(extract) : false
        return isIndexed ? try element.bounds(.boundsForRange, passing: AXUIElement.encoded(piece)) : marked
    }

    private func markerRange(covering piece: Range<Int>, in extract: Extract) throws(AccessibilityError) -> AXTextMarkerRange? {
        switch extract.markers {
        case let held? where held.offsets == piece: return held.range
        default:
            let document = try markerExtent(of: extract)
            let range = document == nil ? nil : try whole.get()
            do throws(AccessibilityError) { return try range.flatMap { whole throws(AccessibilityError) in try markerRange(of: piece, in: whole, at: document) } } catch
                where error.cause == .accessibility(AccessibilityStatus(.notEnoughPrecision))
            { return nil }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func textRuns(
        in range: Range<Int>? = nil, includesBounds: Bool = true, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [TextRun<Element>] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { target throws(AccessibilityError) in
            try target.textRuns(in: range, includesBounds: includesBounds).map { run throws(AccessibilityError) in
                TextRun<Element>(range: run.range, text: run.text, attributes: try run.attributes.mapValues(client.bind), frame: run.frame)
            }
        }
    }
}

extension AXUIElement {
    package func textRuns(in requested: Range<Int>? = nil, includesBounds: Bool = true) throws(AccessibilityError) -> [TextRun<AXElementHandle>] {
        try unprotected { () throws(AccessibilityError) in try TextReader(self, in: requested).runs(includingBounds: includesBounds) } ?? []
    }

    fileprivate static func encoded(_ range: Range<Int>) throws(AccessibilityError) -> CFTypeRef {
        try AttributeValue<AXElementHandle>.characterRange(range).accessibility.required(or: .init(.illegalArgument))
    }

    fileprivate func bounds(_ name: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) -> CGRect? {
        try projectedValue(name, passing: parameter, projecting: \.rect).flatMap { $0.isEmpty ? nil : $0 }
    }
}
