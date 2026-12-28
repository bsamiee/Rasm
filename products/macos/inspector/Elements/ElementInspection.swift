internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct ElementInspection: Sendable {
    enum Scope: Hashable, Sendable {
        case element, window

        func subscription(for selected: Element, timeout: Duration) async throws(AccessibilityError) -> (Element?, [NSAccessibility.Notification]) {
            switch self {
            case .element: return (selected, [.valueChanged, .titleChanged, .moved, .resized, .uiElementDestroyed])
            case .window:
                let (role, window) = try await selected.observations(\.role, \.window, timeout: timeout)
                let names: [NSAccessibility.Notification] = [.windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized]
                return switch (role, window) {
                case (.success(.application), _): (nil, [])
                case (.success(.window), _), (_, .success(selected)): (selected, names)
                default: (try window.get(), names + [.uiElementDestroyed])
                }
            }
        }

        func status(of observation: ElementObservation) -> (message: String?, active: Bool) {
            let refused = observation.registrations.filter { !$0.value.isRegistrationAccepted }.map { name, code in "\(name.rawValue) · \(AccessibilityStatus(code).name)" }.sorted()
            let message: String? =
                switch (self, refused) {
                case (.element, []): "Watching for changes"
                case (.window, []): nil
                default: "Unavailable notifications · " + refused.joined(separator: ", ")
                }
            return (message, refused.count < observation.registrations.count)
        }
    }

    enum Request: Sendable {
        case refresh
        case capabilities
        case attribute(NSAccessibility.Attribute, offset: Int = 0)
        case parameter(NSAccessibility.ParameterizedAttribute, [Int], @Sendable (Element, Duration) async throws(AccessibilityError) -> AttributeValue<Element>)
    }

    struct Parameter: Identifiable, Sendable {
        private struct Input<Value: Sendable>: Sendable {
            let labels: (String, String?)
            let parse: @Sendable (Int, Int?) -> (Value, [Int])?
        }

        let id: NSAccessibility.ParameterizedAttribute
        let labels: (String, String?)
        let request: @Sendable (Int?, Int?) -> Request?

        private init<Argument, Value>(_ attribute: ParameterizedAttribute<Argument, Value>, _ input: Input<Argument>, output: @escaping @Sendable (Value) -> AttributeValue<Element>) {
            id = attribute.name
            labels = input.labels
            request = { first, second in
                switch first {
                case let index? where (0..<NSNotFound).contains(index):
                    input.parse(index, second).map { argument, values in
                        .parameter(attribute.name, values) { element, timeout async throws(AccessibilityError) in
                            output(try await element.parameterizedAttribute(attribute)(argument, timeout: timeout))
                        }
                    }
                default: nil
                }
            }
        }

        static let choices: [Self] = {
            let names = Element.Names()
            let interval = Input<Range<Int>>(labels: ("Start", "End (exclusive)")) { start, end in
                switch end {
                case let end? where (start..<NSNotFound).contains(end): (start..<end, [start, end])
                default: nil
                }
            }
            let cell = Input<(column: Int, row: Int)>(labels: ("Column", "Row")) { column, row in
                switch row {
                case let row? where (0..<NSNotFound).contains(row): ((column, row), [column, row])
                default: nil
                }
            }
            func position(_ label: String) -> Input<Int> { Input(labels: (label, nil)) { index, _ in (index, [index]) } }
            let index = position("Index")
            let range: @Sendable (Range<Int>) -> AttributeValue<Element> = AttributeValue<Element>.characterRange(_:)
            return [
                Self(names.stringForRange, interval, output: AttributeValue.text(value:)), Self(names.boundsForRange, interval, output: AttributeValue.rect(value:)),
                Self(names.attributedStringForRange, interval, output: AttributeValue.attributedText(value:)), Self(names.rtfForRange, interval, output: AttributeValue.data(value:)),
                Self(names.cellForColumnAndRow, cell, output: AttributeValue.element(id:)), Self(names.lineForIndex, index, output: AttributeValue.integer(value:)),
                Self(names.rangeForIndex, index, output: range), Self(names.styleRangeForIndex, index, output: range), Self(names.rangeForLine, position("Line"), output: range)
            ]
        }()
    }

    private(set) var refreshed: ElementSnapshot<Element>?
    private(set) var attribute: (name: NSAccessibility.Attribute, graph: Hierarchy<Element>)?
    private(set) var capabilities: (names: Element.Capabilities, details: ElementMetadata)?
    private(set) var response: (name: NSAccessibility.ParameterizedAttribute, arguments: [Int], value: AttributeValue<Element>)?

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
            next.attribute = (name, graph)
            return (next, graph.rootReading)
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
