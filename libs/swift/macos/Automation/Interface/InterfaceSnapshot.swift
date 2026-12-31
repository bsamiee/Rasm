public import AccessibilityControl
internal import Algorithms
public import AppKit
public import CoreGraphics
internal import Encoding
public import Foundation
public import Keyboard
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct InterfaceSnapshot: Encodable, Sendable {
    public struct ControlDescriptor: Encodable, Equatable, Sendable {
        public let kind: Control.Kind
        public let role: NSAccessibility.Role.RawValue
        public let label: Control.Label?
        public let labels: [String]?
        public let section: String?
        public let help: String?
        public let range: Control.Range?
        public let options: [String]?
        public let shortcut: KeyChord?
        public let mark: String?
        public let opens: Locator?
        public let separated: Bool?
        public let alternate: Locator?
        public let parent: Locator?
        public let positional: Bool
    }

    public struct Opener: Encodable, Sendable {
        public let container: Locator
        public let control: Locator
    }

    @TaggedEncodable public enum Condition: Equatable, Sendable {
        case value(at: Locator, value: AttributeScalar)
        case documents(held: Bool)
        case modal(at: Locator?)
    }

    private enum CodingKeys: CodingKey {
        case build, container, kind, title, modal, layer, size, `default`, cancel, close, opened, at, truncated, opener, documents, conditions, controls, layout, values
    }

    public let build: String?
    public let container: Locator
    public let kind: Container.Kind
    public let title: String?
    public let modal: Bool
    public let layer: CGWindowLevel?
    public let size: CGSize?
    public let `default`: Locator?
    public let cancel: Locator?
    public let close: Locator?
    public let opened: Date
    public let at: Date
    public let truncated: Bool
    public let opener: Opener?
    public let documents: OrderedSet<String>
    public let documentExtensions: OrderedSet<String>
    public let conditions: [Condition]
    public let controls: [String: ControlDescriptor]
    public let layout: [String: CGRect]
    public let values: [String: AttributeScalar]

    init(
        _ container: Container, in open: OrderedDictionary<Int, Container>, build: String?, opener: (control: Control, container: Int)?, opened: Date, at: Date, locator: (Int) -> Locator
    ) throws(AutomationError) {
        let visible = container.controls.filter { $0.kind != .row && $0.kind != .label }
        let addressed = try visible.map { control throws(AutomationError) in (try control.locator.text(), Optional(control)) }
        let keyed = Dictionary(addressed) { _, _ in nil }.compactMapValues(\.self)
        let held: [URL] = open.values.compactMap(\.document)
        self.build = build
        self.container = container.locator
        kind = container.kind
        title =
            switch container.document {
            case nil: container.title
            case .some: nil
            }
        modal = container.modal
        layer = container.layer
        size = container.frame?.size
        self.default = container.default.map(locator)
        cancel = container.cancel.map(locator)
        close = container.close.map(locator)
        self.opened = opened
        self.at = at
        truncated = container.truncated || keyed.count != visible.count
        self.opener = opener.map { entry in Opener(container: open[entry.container]?.locator ?? Locator(steps: Array(entry.control.locator.steps.dropLast())), control: entry.control.locator) }
        documents = OrderedSet(held.flatMap { url in url.isFileURL ? [url.path(percentEncoded: false), url.absoluteString] : [url.absoluteString] })
        documentExtensions = OrderedSet(held.map { url in url.pathExtension.lowercased() })
        let scopes = sequence(first: container) { scope in scope.parent.flatMap { open[$0] } }.prefix(open.count + 1).uniqued(on: \.ref)
        let retained = Set(keyed.values.map(\.ref))
        let choices = scopes.flatMap { scope in scope.controls.filter { (scope.ref != container.ref || retained.contains($0.ref)) && ($0.kind == .choice || $0.kind == .toggle) } }
        let chosen: [Condition] = choices.compactMap { control in control.value?.scalar.map { Condition.value(at: control.locator, value: $0) } }
        let prompt = open.values.last { $0.modal && $0.prompting && !$0.closed }
        let incomplete = truncated || open.values.contains(where: \.truncated)
        let context: [(condition: Condition, observed: Bool)] = [(.documents(held: !held.isEmpty), !held.isEmpty), (.modal(at: prompt?.locator), prompt != nil)]
        conditions = chosen + context.filter { !incomplete || $0.observed }.map(\.condition)
        controls = keyed.mapValues { control in ControlDescriptor(control, locator: locator) }
        layout = container.frame.map { shown in keyed.compactMapValues { control in control.frame?.offsetBy(dx: -shown.origin.x, dy: -shown.origin.y) } } ?? [:]
        values = keyed.filter { _, control in control.kind.traits.valued }.compactMapValues { $0.value?.scalar }
    }
}

extension InterfaceSnapshot.ControlDescriptor {
    init(_ control: Control, locator: (Int) -> Locator) {
        self.init(
            kind: control.kind, role: control.role.rawValue, label: control.label, labels: control.labels, section: control.section, help: control.help, range: control.range,
            options: control.options?.map(\.label), shortcut: control.shortcut, mark: control.mark, opens: control.opens.map(locator), separated: control.separated,
            alternate: control.alternate.map(locator), parent: control.parent.map(locator), positional: control.positional)
    }
}
