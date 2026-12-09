import AppKit
import CoreGraphics
import Encoding
import Foundation
import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

struct InterfaceSnapshot: Encodable, Sendable {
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

    enum Condition: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case at, value, held
        }

        case value(at: Locator, value: AttributeValue.Scalar)
        case documents(held: Bool)
        case modal(at: Locator?)

        func encode(to encoder: any Encoder) throws {
            switch self {
                case .value(let at, let value):
                    var fields = try encoder.encodeTag("value", keyedBy: CodingKeys.self)
                    try fields.encode(at, forKey: .at)
                    try fields.encode(value, forKey: .value)
                case .documents(let held):
                    var fields = try encoder.encodeTag("documents", keyedBy: CodingKeys.self)
                    try fields.encode(held, forKey: .held)
                case .modal(let at):
                    var fields = try encoder.encodeTag("modal", keyedBy: CodingKeys.self)
                    try fields.encodeIfPresent(at, forKey: .at)
            }
        }
    }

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

    init?(
        _ container: Container,
        in open: OrderedDictionary<Int, Container>,
        build: String?,
        opener: (control: Control, container: Int)?,
        after last: Self?,
        at: Date,
        locator: (Int) -> Locator,
    ) throws(AutomationError) {
        let remembered: [Control] = container.controls.filter { control in control.kind != .row && control.kind != .label }
        let keyed: [String: Control] = try Dictionary(remembered.map { control throws(AutomationError) -> (String, Control) in (try control.locator.text(), control) }) { first, _ in first }
        self.build = build
        self.container = container.locator
        kind = container.kind
        title = container.document == nil ? container.title : nil
        modal = container.modal
        layer = container.layer
        self.default = container.default.map(locator)
        cancel = container.cancel.map(locator)
        close = container.close.map(locator)
        controls = keyed.mapValues { control in ControlDescriptor(control, locator: locator) }
        let held: [URL] = open.values.compactMap(\.document)
        let chosen: [Condition] = sequence(first: container) { scope in scope.parent.flatMap { parent in open[parent] } }.prefix(open.count + 1).flatMap(\.controls)
            .compactMap { control in
                [Control.Kind.choice, .toggle].contains(control.kind) ? control.value?.scalar.map { value in Condition.value(at: control.locator, value: value) } : nil
            }
        let conditions: [Condition] = chosen + [.documents(held: !held.isEmpty), .modal(at: open.values.last { shown in shown.modal && shown.prompting }?.locator)]
        let layout: [String: CGRect] = (container.frame?.origin).map { origin in keyed.compactMapValues { control in control.frame?.offsetBy(dx: -origin.x, dy: -origin.y) } } ?? [:]
        let values: [String: AttributeValue.Scalar] = keyed.compactMapValues { control in control.kind.valued ? control.value?.scalar : nil }
        if let last, (last.kind, last.title, last.modal, last.layer) == (kind, title, modal, layer),
            (last.default, last.cancel, last.close, last.controls) == (self.default, cancel, close, controls),
            (last.conditions, last.layout, last.values) == (conditions, layout, values)
        {
            return nil
        }
        size = container.frame?.size
        opened = last?.opened ?? at
        self.at = at
        truncated = container.truncated
        self.opener = opener.map { opener in Opener(container: locator(opener.container), control: opener.control.locator) }
        documents = OrderedSet(held.flatMap { url in url.isFileURL ? [url.path(percentEncoded: false), url.absoluteString] : [url.absoluteString] })
        self.conditions = conditions
        self.layout = layout
        self.values = values
    }
}
