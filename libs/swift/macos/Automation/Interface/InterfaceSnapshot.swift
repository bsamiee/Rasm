internal import AppKit
internal import CoreGraphics
internal import Encoding
internal import Errors
internal import Foundation
internal import OrderedCollections
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct InterfaceSnapshot: Encodable, Sendable {
    // --- [TYPES]

    struct ControlDescriptor: Encodable, Equatable, Sendable {
        let kind: Control.Kind
        let role: String
        let label: Control.Label?
        let labels: [String]?
        let section: String?
        let help: String?
        let range: Control.Range?
        let options: [String]?
        let shortcut: Control.Shortcut?
        let mark: String?
        let opens: Locator?
        let separated: Bool?
        let alternate: Locator?
        let parent: Locator?
        let positional: Bool

        init(_ control: Control, locator: (Int) -> Locator) {
            kind = control.kind
            role = control.role.rawValue
            label = control.label
            labels = control.labels
            section = control.section
            help = control.help
            range = control.range
            options = control.options?.map(\.label)
            shortcut = control.shortcut
            mark = control.mark
            opens = control.opens.map(locator)
            separated = control.separated
            alternate = control.alternate.map(locator)
            parent = control.parent.map(locator)
            positional = control.positional
        }
    }

    struct Opener: Encodable, Sendable {
        let container: Locator
        let control: Locator
    }

    @TaggedEncodable
    enum Condition: Equatable, Sendable {
        case value(at: Locator, value: AttributeValue.Scalar)
        case documents(held: Bool)
        case modal(at: Locator?)
    }

    // --- [PROPERTIES]

    let build: String?
    let container: Locator
    let kind: Container.Kind
    let title: String?
    let modal: Bool
    let layer: CGWindowLevel?
    let size: CGSize?
    let `default`: Locator?
    let cancel: Locator?
    let close: Locator?
    let opened: Date
    let at: Date
    let truncated: Bool
    let opener: Opener?
    let documents: OrderedSet<String>
    let conditions: [Condition]
    let controls: [String: ControlDescriptor]
    let layout: [String: CGRect]
    let values: [String: AttributeValue.Scalar]

    // --- [INITIALIZATION]

    init(
        _ container: Container,
        in open: OrderedDictionary<Int, Container>,
        build: String?,
        opener: (control: Control, container: Int)?,
        after last: Self?,
        at: Date,
        locator: (Int) -> Locator,
    ) throws(DomainError<AutomationReason>) {
        let remembered: [Control] = container.controls.filter { control in control.kind != .row && control.kind != .label }
        let keyed: [String: Control] = try Dictionary(
            remembered.map { control throws(DomainError<AutomationReason>) -> (String, Control) in (try control.locator.text(), control) }
        ) { first, _ in first }
        self.build = build
        self.container = container.locator
        kind = container.kind
        title = container.document == nil ? container.title : nil
        modal = container.modal
        layer = container.layer
        size = container.frame?.size
        self.default = container.default.map(locator)
        cancel = container.cancel.map(locator)
        close = container.close.map(locator)
        opened = last?.opened ?? at
        self.at = at
        truncated = container.truncated
        self.opener = opener.flatMap { entry in open[entry.container].map { source in Opener(container: source.locator, control: entry.control.locator) } }
        let held: [URL] = open.values.compactMap(\.document)
        documents = OrderedSet(held.map { url in url.pathExtension.lowercased() })
        let chosen: [Condition] = sequence(first: container) { scope in scope.parent.flatMap { parent in open[parent] } }
            .prefix(open.count + 1)
            .flatMap(\.controls)
            .compactMap { control in
                [Control.Kind.choice, .toggle].contains(control.kind)
                    ? control.value?.scalar.map { value in Condition.value(at: control.locator, value: value) }
                    : nil
            }
        conditions = chosen + [.documents(held: !held.isEmpty), .modal(at: open.values.last { shown in shown.modal && shown.prompting }?.locator)]
        controls = keyed.mapValues { control in ControlDescriptor(control, locator: locator) }
        let origin: CGPoint? = container.frame?.origin
        layout =
            if let origin {
                keyed.compactMapValues { control -> CGRect? in
                    control.frame?.offsetBy(dx: -origin.x, dy: -origin.y)
                }
            } else {
                [:]
            }
        values = keyed.compactMapValues { control in control.kind.valued ? control.value?.scalar : nil }
    }
}
