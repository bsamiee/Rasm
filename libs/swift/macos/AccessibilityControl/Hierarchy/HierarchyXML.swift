package import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import OrderedCollections

// --- [VALUES] --------------------------------------------------------------------------

private let metadataRelationships: Set<NSAccessibility.Attribute> = [.children, .childrenInNavigationOrderAttribute, .selectedChildren, .rows, .columns, .tabs, .windows]
private let metadataFlags: Set<NSAccessibility.Attribute> = [.enabled, .focused, .selected, .expanded, .containsProtectedContent]
private let metadataActions: Set<NSAccessibility.Action> = [
    .press, .increment, .decrement, .confirm, .cancel, .delete, .showMenu, .pick, .raise, .scrollToVisibleAction, .showAlternateUI, .showDefaultUI
]
private let metadataRoles: Set<NSAccessibility.Role> = [
    .unknown, .button, .radioButton, .checkBox, .slider, .tabGroup, .textField, .staticText, .textArea, .scrollArea, .popUpButton, .menuButton, .table, .application, .group, .radioGroup, .list,
    .scrollBar, .valueIndicator, .image, .menuBar, .menuBarItem, .menu, .menuItem, .column, .row, .toolbar, .busyIndicator, .progressIndicator, .window, .drawer, .systemWide, .outline, .incrementor,
    .browser, .comboBox, .splitGroup, .splitter, .colorWell, .growArea, .sheet, .helpTag, .matte, .ruler, .rulerMarker, .link, .disclosureTriangle, .grid, .relevanceIndicator, .dateTimeAreaRole,
    .levelIndicator, .cell, .popover, .pageRole, .headingRole, .listMarkerRole, .webAreaRole, .layoutArea, .layoutItem, .handle
]
private let metadataSubroles: Set<NSAccessibility.Subrole> = [
    .unknown, .closeButton, .zoomButton, .minimizeButton, .toolbarButton, .tableRow, .outlineRow, .secureTextField, .standardWindow, .dialog, .systemDialog, .floatingWindow, .systemFloatingWindow,
    .incrementArrow, .decrementArrow, .incrementPage, .decrementPage, .searchField, .textAttachment, .textLink, .timeline, .sortButton, .ratingIndicator, .contentList, .definitionList,
    .fullScreenButton, .toggle, .switch, .descriptionList, .tabButtonSubrole, .collectionListSubrole, .sectionListSubrole, .suggestionSubrole
]

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hierarchy {
    public enum XMLContent: Equatable, Sendable { case all, metadata, unprotected }

    private struct Projection {
        let node: Node
        let depth: Int
        let withheld: Bool
        let includesContent: Bool
        let fields: [ElementSnapshot<Reference>.Field]
        let edges: [Edge]

        init(_ node: Node, depth: Int, content: XMLContent, includingField: (Reference, NSAccessibility.Attribute) -> Bool) {
            let withheld = !ElementSnapshot<Reference>.canDisclose(node.fields, allowingUnspecified: content != .unprotected)
            let includesContent = content != .metadata && !withheld
            (self.node, self.depth, self.withheld, self.includesContent) = (node, depth, withheld, includesContent)
            let visible = node.fields.filter { includesContent || $0.isMetadata && (!withheld || !metadataRelationships.contains($0.name)) }
            let linked = node.edges.filter { !withheld && (includesContent || metadataRelationships.contains($0.attribute)) }
            let admitted = OrderedSet(visible.map(\.name)).union(linked.map(\.attribute)).filter { includingField(node.id, $0) }
            fields = visible.filter { admitted.contains($0.name) }
            edges = linked.filter { admitted.contains($0.attribute) }
        }
    }

    // --- [REACHABILITY]

    private func projections(_ content: XMLContent, including: @escaping (Reference) -> Bool, includingField: @escaping (Reference, NSAccessibility.Attribute) -> Bool) -> [Projection] {
        let start = OrderedDictionary(uniqueKeysWithValues: [(root, 0)])
        return Array(
            sequence(state: (frontier: start, index: 0)) { state -> Projection? in
                let next = state.frontier.elements.dropFirst(state.index).first
                return next.flatMap { id, depth in self[id].map { Projection($0, depth: depth, content: content, includingField: includingField) } }.map { projection in
                    let children = projection.edges.flatMap(\.elements).filter(including).compactMap { self[$0].map { ($0.id, projection.depth + 1) } }
                    state.frontier.merge(children) { first, _ in first }
                    state.index += 1
                    return projection
                }
            })
    }

    // --- [ENCODING]

    public func writeXML(
        to output: inout some TextOutputStream, content: XMLContent = .unprotected, prettyPrinted: Bool = true, file: StaticString = #fileID, line: UInt = #line
    ) throws(AccessibilityError) { try writeXML(to: &output, content: content, prettyPrinted: prettyPrinted, including: { _ in true }, file: file, line: line) }

    package func writeXML(
        to output: inout some TextOutputStream, content: XMLContent = .unprotected, prettyPrinted: Bool = true, including: @escaping (Reference) -> Bool,
        includingField: @escaping (Reference, NSAccessibility.Attribute) -> Bool = { _, _ in true }, file: StaticString = #fileID, line: UInt = #line
    ) throws(AccessibilityError) {
        do throws(AccessibilityError) {
            let selected =
                switch root {
                case let root where including(root): projections(content, including: including, includingField: includingField)
                default: throw AccessibilityError.absent
                }
            let linked = selected.lazy.flatMap(\.edges).flatMap(\.elements)
            let referenced = selected.lazy.flatMap(\.fields).flatMap { field -> [Reference] in field.observation.projected?.references ?? [] }
            let identifiers = OrderedSet(selected.lazy.map(\.node.id)).union(linked.filter(including)).union(referenced.filter(including))
            let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
            let (options, separator): (XMLNode.Options, String) =
                switch prettyPrinted {
                case true: (.nodePrettyPrint, "\n")
                case false: ([], "")
                }
            let reported =
                switch content {
                case .all where selected.count == nodes.count: visited
                default: selected.count
                }
            let origin = identifiers.firstIndex(of: root).map { " root=\"\($0)\"" } ?? ""
            output.write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\(separator)<hierarchy\(origin) visited=\"\(reported)\">")
            limits.forEach { output.write(separator + Self.xml("limit", attributes: ["kind": $0.rawValue]).xmlString) }
            try AccessibilityError.catching {
                try selected.enumerated().forEach { index, projection throws(AccessibilityError) in
                    let node = projection.node
                    let attributes = try projection.fields.map { field throws(AccessibilityError) in
                        try Self.xml(field, identifiers: identifiers, encoder: encoder, truncating: node.stringTruncationRequested.contains(field.name))
                    }
                    let relationships = projection.edges.map { edge in
                        let observed = node.fields.first { $0.name == edge.attribute }?.observation.projected
                        let links = edge.references.enumerated().map { position, reference -> XMLElement in
                            let link: [String: String] =
                                switch reference.flatMap(identifiers.firstIndex(of:)) {
                                case let id? where id < selected.count: ["id": String(id)]
                                case let id?: ["id": String(id), "state": "unresolved"]
                                case nil where reference == nil: edge.slot(position, in: observed)
                                case nil: ["state": "unresolved"]
                                }
                            return Self.xml("reference", attributes: link)
                        }
                        return Self.xml("relationship", attributes: ["name": edge.attribute.rawValue], count: edge.count, offset: edge.offset, children: links)
                    }
                    let names = node.metadata.actions?[case: \.success] ?? []
                    let details: (actions: [NSAccessibility.Action], parameters: [NSAccessibility.ParameterizedAttribute]) =
                        switch (projection.includesContent, projection.withheld) {
                        case (true, _): (names, node.metadata.parameterizedAttributeNames?[case: \.success] ?? [])
                        case (false, false): (names.filter(metadataActions.contains), [])
                        case (false, true): ([], [])
                        }
                    let actions = details.actions.sorted { left, right in left.rawValue < right.rawValue }.map { name in
                        let (attributes, description): ([String: String], String?) =
                            switch (projection.includesContent, node.metadata.descriptions?[name]) {
                            case (true, .failure(let error)?): (["name": name.rawValue, "descriptionError": String(describing: error)], nil)
                            case (true, .success(nil)?): (["name": name.rawValue, "descriptionState": "absent"], nil)
                            case (true, .success(let value?)?): (["name": name.rawValue, "descriptionState": "value"], value)
                            default: (["name": name.rawValue], nil)
                            }
                        return Self.xml("action", attributes: attributes, text: description)
                    }
                    let parameters = details.parameters.sorted { left, right in left.rawValue < right.rawValue }.map { name in Self.xml("parameterizedAttribute", attributes: ["name": name.rawValue]) }
                    let failures: [(String?, AccessibilityError?)] = [
                        (nil, node.error), ("actions", node.metadata.actions?[case: \.failure]), ("parameterizedAttributes", node.metadata.parameterizedAttributeNames?[case: \.failure])
                    ]
                    let reasons = failures.compactMap { operation, failure in
                        failure.map { error in
                            let detail: String? =
                                switch projection.includesContent {
                                case true: String(describing: error)
                                case false: nil
                                }
                            let code = error.cause[case: \.accessibility].map { String($0.errorCode) }
                            return Self.xml("error", attributes: ["operation": operation, "code": code].compactMapValues(\.self), text: detail)
                        }
                    }
                    let limits = node.limits.map { Self.xml("limit", attributes: ["kind": $0.rawValue]) }
                    let parts: [[XMLElement]] = [limits, reasons, attributes, relationships, actions, parameters]
                    var identity = ["id": String(index), "depth": String(projection.depth), "source": node.source.rawValue]
                    switch projection.includesContent {
                    case true:
                        identity["actionCount"] = (node.metadata.actions?[case: \.success]).map { String($0.count) }
                        identity["parameterizedAttributeCount"] = (node.metadata.parameterizedAttributeNames?[case: \.success]).map { String($0.count) }
                    case false: break
                    }
                    let element = Self.xml("element", attributes: identity, children: parts.flatMap { $0 })
                    output.write(separator + element.xmlString(options: options))
                }
            }
            output.write(separator + "</hierarchy>")
        } catch { throw error.located(file: file, line: line) }
    }

    private static func xml(_ field: ElementSnapshot<Reference>.Field, identifiers: OrderedSet<Reference>, encoder: JSONEncoder, truncating: Bool) throws(AccessibilityError) -> XMLElement {
        let (details, payload): ([String: String], String?) =
            switch field.observation.resolving(identifiers.firstIndex(of:)) {
            case .value(let projected):
                switch projected.xmlState {
                case let state?: (state, nil)
                case nil: (["state": "value", "encoding": "json"], try AccessibilityError.catching { try String(decoding: encoder.encode(projected), as: UTF8.self) })
                }
            case .refused(let status): (["state": "refused", "code": String(status.rawValue)], nil)
            case .unanswered: (["state": "unanswered"], nil)
            case .malformed: (["state": "malformed"], nil)
            case .null: (["state": "null"], nil)
            case .missing: (["state": "missing"], nil)
            }
        var attributes = details
        attributes["name"] = field.name.rawValue
        switch truncating {
        case true: attributes["truncateStrings"] = String(truncating)
        case false: break
        }
        return xml("attribute", attributes: attributes, count: field.count, offset: field.offset, text: payload)
    }

    private static func xml(_ name: String, attributes: [String: String] = [:], count: Int? = nil, offset: Int = 0, text: String? = nil, children: [XMLElement] = []) -> XMLElement {
        var fields = attributes
        fields["count"] = count.map(String.init)
        fields["offset"] =
            switch offset {
            case 0: nil
            default: String(offset)
            }
        let encoded = text?.xmlRepresentation(allowing: .xmlText)
        let encodedAttributes =
            fields.flatMap { key, value -> [(String, String)] in
                let entry = value.xmlRepresentation(allowing: .xmlAttribute)
                return [(key, entry.text)] + (entry.encoding.map { [(key + "Encoding", $0)] } ?? [])
            } + (encoded?.encoding.map { [("textEncoding", $0)] } ?? [])
        let element = XMLElement(name: name)
        element.attributes = encodedAttributes.sorted { left, right in left.0 < right.0 }.compactMap { XMLNode.attribute(withName: $0.0, stringValue: $0.1) as? XMLNode }
        let payload = encoded.flatMap { XMLNode.text(withStringValue: $0.text) as? XMLNode }
        element.setChildren((payload.map { [$0] } ?? []) + children)
        return element
    }
}

extension Hierarchy.Edge {
    fileprivate func slot(_ position: Int, in observed: AttributeValue<Reference>?) -> [String: String] {
        let member: AttributeValue<Reference>? =
            switch observed {
            case .list(let items)? where items.indices.contains(position): items[position]
            case .list?: nil
            default: observed
            }
        return switch member {
        case nil, .element?: ["state": "unresolved"]
        case .record? where attribute == .sections: ["state": "unresolved"]
        case let value?: value.xmlState ?? ["state": "malformed"]
        }
    }
}

extension AttributeValue {
    fileprivate var xmlState: [String: String]? {
        switch self {
        case .refused(let status): ["state": "refused", "code": String(status.rawValue)]
        case .unresolved: ["state": "unresolved"]
        case .truncated: ["state": "truncated"]
        case .malformed: ["state": "malformed"]
        case .null: ["state": "null"]
        default: nil
        }
    }
}

extension ElementSnapshot.Field {
    fileprivate var isMetadata: Bool {
        let known = metadataRelationships.contains(name) || metadataFlags.contains(name) || [.role, .subrole, .position, .size].contains(name)
        return switch (name, observation) {
        case (.role, .value(.text(let role))): metadataRoles.contains(.init(rawValue: role))
        case (.subrole, .value(.text(let subrole))): metadataSubroles.contains(.init(rawValue: subrole))
        case (.position, .value(.point)), (.size, .value(.size)): true
        case (_, .value(let value)) where value.flag != nil: metadataFlags.contains(name)
        case (_, .value(.list(let values))): metadataRelationships.contains(name) && values.allSatisfy { $0.element != nil || $0.xmlState != nil }
        case (_, .value(let value)): known && value.xmlState != nil
        default: known
        }
    }
}

extension String {
    fileprivate func xmlRepresentation(allowing characters: CharacterSet) -> (text: String, encoding: String?) {
        unicodeScalars.first { !characters.contains($0) }.map { _ in (Data(utf8).base64EncodedString(), "base64") } ?? (self, nil)
    }
}

extension CharacterSet {
    fileprivate static let xmlAttribute = CharacterSet(charactersIn: "\u{20}"..."\u{d7ff}").union(CharacterSet(charactersIn: "\u{e000}"..."\u{fffd}")).union(
        CharacterSet(charactersIn: "\u{10000}"..."\u{10ffff}"))
    fileprivate static let xmlText = xmlAttribute.union(CharacterSet(charactersIn: "\u{9}\u{a}"))
}
