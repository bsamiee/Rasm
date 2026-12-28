internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import CoreGraphics
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ElementInspection: Sendable {
    enum Request: Sendable {
        case refresh
        case capabilities
        case attribute(NSAccessibility.Attribute, offset: Int = 0)
        case parameter(NSAccessibility.ParameterizedAttribute, [String], @Sendable (Element, Duration) async throws(AccessibilityError) -> AttributeValue<Element>)
    }

    struct Parameter: Identifiable, Sendable {
        private struct Input<Value: Sendable>: Sendable {
            let labels: (String, String?)
            let guidance: String
            let parse: @Sendable (String, String) -> (Value, [String])?
        }

        let id: NSAccessibility.ParameterizedAttribute
        let labels: (String, String?)
        let guidance: String
        let request: @Sendable (String, String) -> Request?

        private init<Argument, Value>(_ attribute: ParameterizedAttribute<Argument, Value>, _ input: Input<Argument>, output: @escaping @Sendable (Value) -> AttributeValue<Element>) {
            id = attribute.name
            labels = input.labels
            guidance = input.guidance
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
            let interval = Input<Range<Int>>(labels: ("Start (UTF-16)", "End (exclusive)"), guidance: "Enter nonnegative UTF-16 offsets with the end at or after the start.") { first, second in
                switch (index(first), index(second)) {
                case (let start?, let end?) where start <= end: (start..<end, [String(start), String(end)])
                default: nil
                }
            }
            let cell = Input<(column: Int, row: Int)>(labels: ("Column", "Row"), guidance: "Enter whole column and row numbers starting at zero.") { first, second in
                switch (index(first), index(second)) {
                case (let column?, let row?): ((column, row), [String(column), String(row)])
                default: nil
                }
            }
            func position(_ label: String) -> Input<Int> {
                Input(labels: (label, nil), guidance: "Enter a whole number starting at zero.") { first, _ in index(first).map { ($0, [String($0)]) } }
            }
            func coordinates<Value: Sendable>(_ labels: (String, String), _ convert: @escaping @Sendable (CGFloat, CGFloat) -> Value) -> Input<Value> {
                Input(labels: labels, guidance: "Enter two finite numbers.") { first, second in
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

    @concurrent func reading(_ request: Request, from element: Element, timeout: Duration) async throws(AccessibilityError) -> (Self, Result<ElementSnapshot<Element>, AccessibilityError>) {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        func remaining() throws(AccessibilityError) -> Duration { try HierarchyCapture.remaining(until: deadline) }
        func snapshot(
            _ attributes: [NSAccessibility.Attribute] = [], details: ElementSnapshotRequest.Details = [], checking: [NSAccessibility.Attribute] = []
        ) async -> Result<ElementSnapshot<Element>, AccessibilityError> {
            await Result { () async throws(AccessibilityError) in
                let request = ElementSnapshotRequest(attributes: attributes, details: details, checkingSettable: checking, retryingOmissions: true, excludingProtectedContent: true)
                return try await element.snapshot(request, timeout: remaining())
            }
        }
        func protected<Value: Sendable>(
            details: ElementSnapshotRequest.Details = [], _ read: () async throws(AccessibilityError) -> Value
        ) async throws(AccessibilityError) -> ((Value, ElementMetadata)?, Result<ElementSnapshot<Element>, AccessibilityError>) {
            let before = await snapshot()
            switch before {
            case .success(let reading) where reading.canDisclose: break
            default: return (nil, before)
            }
            let outcome = await Result(catching: read)
            let after = await snapshot(details: details)
            return switch after {
            case .success(let reading) where reading.canDisclose: ((try outcome.get(), reading.metadata), after)
            default: (nil, after)
            }
        }
        var next = self
        switch request {
        case .refresh:
            let reading = await snapshot(HierarchyCapture.attributes)
            next.refreshed = try? reading.get()
            return (next, reading)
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
                let refreshed = await snapshot(checking: [name])
                switch refreshed {
                case .success(let observed) where observed.canDisclose: next.attribute = (name, graph, observed.metadata.writability[name])
                default: return (next, refreshed)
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
            return (next, evidence)
        case .parameter(let name, let arguments, let read):
            let (response, evidence) = try await protected { () async throws(AccessibilityError) in try await read(element, remaining()) }
            next.response = response.map { value, _ in (name, arguments, value) }
            return (next, evidence)
        }
    }
}
