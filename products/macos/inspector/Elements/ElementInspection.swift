internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import CoreGraphics
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct ElementInspection: Sendable {
    enum Request: Sendable {
        case refresh
        case capabilities
        case attribute(NSAccessibility.Attribute, offset: Int = 0)
        case parameter(NSAccessibility.ParameterizedAttribute, [String], @Sendable (Element, Duration) async throws(AccessibilityError) -> AttributeValue<Element>)
    }

    struct Parameter: Identifiable, Sendable {
        private struct Input<Value: Sendable>: Sendable {
            let labels: (String, String?)
            let parse: @Sendable (String, String) -> (Value, [String])?
        }

        let id: NSAccessibility.ParameterizedAttribute
        let labels: (String, String?)
        let request: @Sendable (String, String) -> Request?

        private init<Argument, Value>(_ attribute: ParameterizedAttribute<Argument, Value>, _ input: Input<Argument>, output: @escaping @Sendable (Value) -> AttributeValue<Element>) {
            id = attribute.name
            labels = input.labels
            request = { first, second in
                input.parse(first, second).map { argument, values in
                    .parameter(attribute.name, values) { element, timeout async throws(AccessibilityError) in
                        output(try await element.parameterizedAttribute(attribute)(argument, timeout: timeout))
                    }
                }
            }
        }

        static let choices: [Self] = {
            let names = Element.Names()
            @Sendable func index(_ text: String) -> Int? {
                Int(text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { value in
                    switch value {
                    case 0..<NSNotFound: value
                    default: nil
                    }
                }
            }
            let interval = Input<Range<Int>>(labels: ("Start (UTF-16)", "End (exclusive)")) { first, second in
                switch (index(first), index(second)) {
                case (let start?, let end?) where start <= end: (start..<end, [String(start), String(end)])
                default: nil
                }
            }
            let cell = Input<(column: Int, row: Int)>(labels: ("Column", "Row")) { first, second in
                switch (index(first), index(second)) {
                case (let column?, let row?): ((column, row), [String(column), String(row)])
                default: nil
                }
            }
            func position(_ label: String) -> Input<Int> { Input(labels: (label, nil)) { first, _ in index(first).map { ($0, [String($0)]) } }
            func coordinates<Value: Sendable>(_ labels: (String, String), _ convert: @escaping @Sendable (CGFloat, CGFloat) -> Value) -> Input<Value> {
                Input(labels: labels) { first, second in
                    switch (Double(first.trimmingCharacters(in: .whitespacesAndNewlines)), Double(second.trimmingCharacters(in: .whitespacesAndNewlines))) {
                    case (let x?, let y?) where x.isFinite && y.isFinite: (convert(CGFloat(x), CGFloat(y)), [String(x), String(y)])
                    default: nil
                    }
                }
            }
            let screenPoint = coordinates(("Screen X", "Screen Y")) { CGPoint(x: $0, y: $1) }
            let layoutPoint = coordinates(("Layout X", "Layout Y")) { CGPoint(x: $0, y: $1) }
            let size = coordinates(("Width", "Height")) { CGSize(width: $0, height: $1) }
            let offset = position("Index (UTF-16)")
            let range: @Sendable (Range<Int>) -> AttributeValue<Element> = AttributeValue<Element>.characterRange(_:)
            return [
                Self(names.stringForRange, interval, output: AttributeValue.text(value:)), Self(names.boundsForRange, interval, output: AttributeValue.rect(value:)),
                Self(names.attributedStringForRange, interval, output: AttributeValue.attributedText(value:)), Self(names.rtfForRange, interval, output: AttributeValue.data(value:)),
                Self(names.cellForColumnAndRow, cell, output: AttributeValue.element(id:)), Self(names.lineForIndex, offset, output: AttributeValue.integer(value:)),
                Self(names.rangeForIndex, offset, output: range), Self(names.styleRangeForIndex, offset, output: range), Self(names.rangeForLine, position("Line"), output: range),
                Self(names.rangeForPosition, screenPoint, output: range), Self(names.layoutPointForScreenPoint, screenPoint, output: AttributeValue.point(value:)),
                Self(names.screenPointForLayoutPoint, layoutPoint, output: AttributeValue.point(value:)),
                Self(names.layoutSizeForScreenSize, size, output: AttributeValue.size(value:)), Self(names.screenSizeForLayoutSize, size, output: AttributeValue.size(value:))
            ]
        }()
    }

    private(set) var refreshed: ElementSnapshot<Element>?
    private(set) var attribute: (name: NSAccessibility.Attribute, graph: Hierarchy<Element>, writability: Result<Bool, AccessibilityError>?)?
    private(set) var capabilities: (names: Element.Capabilities, details: ElementMetadata)?
    private(set) var response: (name: NSAccessibility.ParameterizedAttribute, arguments: [String], value: AttributeValue<Element>)?

    // --- [READING]

    func reading(_ request: Request, from element: Element, timeout: Duration) async throws(AccessibilityError) -> (Self, Result<ElementSnapshot<Element>, AccessibilityError>) {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        func remaining() throws(AccessibilityError) -> Duration { try HierarchyCapture.remaining(until: deadline) }
        func snapshot(_ attributes: [NSAccessibility.Attribute] = [], details: ElementSnapshotRequest.Details = []) async throws(AccessibilityError) -> ElementSnapshot<Element> {
            try await element.snapshot(.init(attributes: attributes, details: details, retryingOmissions: true, excludingProtectedContent: true), timeout: remaining())
        }
        func protected<Value: Sendable>(
            details: ElementSnapshotRequest.Details = [], _ read: () async throws(AccessibilityError) -> Value
        ) async throws(AccessibilityError) -> ((Value, ElementMetadata)?, ElementSnapshot<Element>) {
            let before = try await snapshot()
            switch before.canDisclose {
            case false: return (nil, before)
            case true: break
            }
            let outcome = await Result(catching: read)
            let after = try await snapshot(details: details)
            return switch after.canDisclose {
            case true: ((try outcome.get(), after.metadata), after)
            case false: (nil, after)
            }
        }
        var next = self
        switch request {
        case .refresh:
            let reading = try await snapshot(HierarchyCapture.attributes)
            next.refreshed = reading
            return (next, .success(reading))
        case .attribute(let name, let offset):
            let offsets: [NSAccessibility.Attribute: Int] =
                switch offset {
                case 0: [:]
                default: [name: offset]
                }
            let graph = try await element.hierarchy(
                .init(
                    attributes: [name], relationships: [], maxDepth: 0, maxNodes: 1, maxArrayCount: HierarchyCapture.pageSize, arrayOffsets: offsets, timeout: remaining(),
                    excludingProtectedContent: true))
            let evidence = graph.rootReading
            switch (evidence, offset, attribute) {
            case (.success(let captured), 0, _) where captured.canDisclose:
                let refreshed = await Result { () async throws(AccessibilityError) in
                    try await element.snapshot(.init(attributes: [], checkingSettable: [name], excludingProtectedContent: true), timeout: remaining())
                }
                switch refreshed {
                case .success(let protection) where !protection.canDisclose: return (next, .success(protection))
                case .success(let observed): next.attribute = (name, graph, observed.metadata.writability[name])
                case .failure(let error) where error.cause == .cancelled: throw error
                case .failure(let error): next.attribute = (name, graph, .failure(error))
                }
            case (_, _, let previous?) where previous.name == name: next.attribute = (name, graph, previous.writability)
            default: next.attribute = (name, graph, nil)
            }
            return (next, evidence)
        case .capabilities:
            let (report, evidence) = try await protected(details: [.actionDescriptions, .settableValue]) { () async throws(AccessibilityError) in
                try await element.capabilities([.attributes, .parameterizedAttributes], timeout: remaining())
            }
            next.capabilities = report
            return (next, .success(evidence))
        case .parameter(let name, let arguments, let read):
            let (response, evidence) = try await protected { () async throws(AccessibilityError) in try await read(element, remaining()) }
            next.response = response.map { value, _ in (name, arguments, value) }
            return (next, .success(evidence))
        }
    }
}
