internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import DequeModule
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
    .levelIndicator, .cell, .popover, .pageRole, .headingRole, .listMarkerRole, .webAreaRole, .layoutArea, .layoutItem, .handle, .dateField, .timeField, .dockItem, .imageMap
]

private let metadataSubroles = Set<NSAccessibility.Subrole>([
    .unknown, .closeButton, .zoomButton, .minimizeButton, .toolbarButton, .tableRow, .outlineRow, .secureTextField, .standardWindow, .dialog, .systemDialog, .floatingWindow, .systemFloatingWindow,
    .incrementArrow, .decrementArrow, .incrementPage, .decrementPage, .searchField, .textAttachment, .textLink, .timeline, .sortButton, .ratingIndicator, .contentList, .definitionList,
    .fullScreenButton, .toggle, .switch, .descriptionList, .tabButtonSubrole, .collectionListSubrole, .sectionListSubrole, .suggestionSubrole, .applicationDialog, .applicationAlertDialog, .segment,
    .applicationDockItem, .dockExtraDockItem, .documentDockItem, .folderDockItem, .minimizedWindowDockItem, .processSwitcherList, .separatorDockItem, .trashDockItem, .urlDockItem
]).union(
    [
        kAXDecorativeSubrole, kAXApplicationAlertSubrole, kAXApplicationGroupSubrole, kAXApplicationLogSubrole, kAXApplicationMarqueeSubrole, kAXApplicationStatusSubrole, kAXApplicationTimerSubrole,
        kAXAudioSubrole, kAXCodeStyleGroupSubrole, kAXDefinitionSubrole, kAXDeleteStyleGroupSubrole, kAXDetailsSubrole, kAXDocumentArticleSubrole, kAXDocumentMathSubrole, kAXDocumentNoteSubrole,
        kAXEmptyGroupSubrole, kAXFieldsetSubrole, kAXFileUploadButtonSubrole, kAXInsertStyleGroupSubrole, kAXLandmarkBannerSubrole, kAXLandmarkComplementarySubrole, kAXLandmarkContentInfoSubrole,
        kAXLandmarkMainSubrole, kAXLandmarkNavigationSubrole, kAXLandmarkRegionSubrole, kAXLandmarkSearchSubrole, kAXMathFenceOperatorSubrole, kAXMathFencedSubrole, kAXMathFractionSubrole,
        kAXMathIdentifierSubrole, kAXMathMultiscriptSubrole, kAXMathNumberSubrole, kAXMathOperatorSubrole, kAXMathRootSubrole, kAXMathRowSubrole, kAXMathSeparatorOperatorSubrole,
        kAXMathSquareRootSubrole, kAXMathSubscriptSuperscriptSubrole, kAXMathTableCellSubrole, kAXMathTableRowSubrole, kAXMathTableSubrole, kAXMathTextSubrole, kAXMathUnderOverSubrole,
        kAXMeterSubrole, kAXRubyInlineSubrole, kAXRubyTextSubrole, kAXSubscriptStyleGroupSubrole, kAXSummarySubrole, kAXSuperscriptStyleGroupSubrole, kAXTabPanelSubrole, kAXTermSubrole,
        kAXTimeGroupSubrole, kAXUserInterfaceTooltipSubrole, kAXVideoSubrole, kAXWebApplicationSubrole
    ].map(NSAccessibility.Subrole.init(rawValue:)))

// --- [TYPES] ---------------------------------------------------------------------------

extension Hierarchy {
    public enum XMLContent: Equatable, Sendable { case all, metadata, unprotected }

    private struct Projection {
        let node: Node
        let depth: Int
        let isDisclosed: Bool
        let includesContent: Bool
        let fields: [ElementSnapshot<Reference>.Field]
        let edges: [Edge]

        init(_ node: Node, depth: Int, content: XMLContent, includingField: ((Reference, Int) -> Bool)?) {
            let isDisclosed = node.snapshot.protection.map { $0 == .success(false) } ?? (content != .unprotected)
            let includesContent = isDisclosed && content != .metadata
            (self.node, self.depth, self.isDisclosed, self.includesContent) = (node, depth, isDisclosed, includesContent)
            let fields = node.fields.enumerated().compactMap { index, field in
                let isPermitted = includesContent || field.isMetadata && (isDisclosed || !metadataRelationships.contains(field.name))
                return isPermitted && includingField?(node.id, index) != false ? field : nil
            }
            self.fields = fields
            edges =
                isDisclosed ? fields.compactMap { field in node.relationships.contains(field.name) && (includesContent || metadataRelationships.contains(field.name)) ? Edge(field: field) : nil } : []
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hierarchy {
    public func writeXML(
        to output: inout some TextOutputStream, content: XMLContent = .unprotected, prettyPrinted: Bool = true, including: @escaping (Reference) -> Bool = { _ in true },
        includingField: ((Reference, Int) -> Bool)? = nil, file: StaticString = #fileID, line: UInt = #line
    ) throws(AccessibilityError) {
        do throws(AccessibilityError) {
            try AccessibilityError.require(including(root), .absent)
            let (selected, identifiers) = projections(content, including: including, includingField: includingField)
            let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
            let separator = prettyPrinted ? "\n" : ""
            let reported = content == .all && selected.count == nodes.count ? visited : selected.count
            let origin = identifiers.firstIndex(of: root).map { " root=\"\($0)\"" } ?? ""
            output.write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\(separator)<hierarchy\(origin) visited=\"\(reported)\">")
            output.write(limits.lazy.map { separator + Self.xml("limit", attributes: ["kind": $0.rawValue]).xmlString }.joined())
            output = try AccessibilityError.catching {
                try selected.enumerated().reduce(into: output) { stream, entry throws(AccessibilityError) in
                    let element = try Self.xml(entry.element, at: entry.offset, among: selected.count, identifiers: identifiers, encoder: encoder)
                    stream.write(separator + element.xmlString(options: prettyPrinted ? .nodePrettyPrint : []))
                }
            }
            output.write(separator + "</hierarchy>")
        } catch { throw error.located(file: file, line: line) }
    }

    private func projections(_ content: XMLContent, including: (Reference) -> Bool, includingField: ((Reference, Int) -> Bool)?) -> ([Projection], OrderedSet<Reference>) {
        var seen: Set<Reference> = [root]
        var pending: Deque<(Reference, Int)> = [(root, 0)]
        var selected: [Projection] = []
        var boundary: [Reference] = []
        func admit(_ id: Reference) -> Bool { seen.insert(id).inserted && including(id) }
        while let (id, depth) = pending.popFirst(), let node = self[id] {
            let projection = Projection(node, depth: depth, content: content, includingField: includingField)
            selected.append(projection)
            let references: [Reference] = projection.edges.lazy.flatMap(\.elements).filter(admit)
            let (unbound, children) = references.partitioned { self[$0] != nil }
            boundary.append(contentsOf: unbound)
            pending.append(contentsOf: children.lazy.map { ($0, depth + 1) })
        }
        let nested: [Reference] = selected.lazy.flatMap(\.fields).flatMap { $0.observation.projected?.references ?? [] }.filter(admit)
        return (selected, OrderedSet(selected.lazy.map(\.node.id)).union(boundary).union(nested))
    }

    private static func xml(_ projection: Projection, at index: Int, among count: Int, identifiers: OrderedSet<Reference>, encoder: JSONEncoder) throws(AccessibilityError) -> XMLElement {
        let (node, metadata) = (projection.node, projection.node.metadata)
        let attributes = try projection.fields.map { field throws(AccessibilityError) in
            try xml(field, identifiers: identifiers, encoder: encoder, truncating: node.stringTruncationRequested.contains(field.name))
        }
        let relationships = projection.edges.map { edge in
            let links = edge.references.enumerated().map { position, reference in
                let identifier = reference.flatMap(identifiers.firstIndex(of:))
                let state = identifier.map { $0 < count ? [:] : ["state": "unresolved"] } ?? (reference == nil ? edge.slot(position) : ["state": "unresolved"])
                return xml("reference", attributes: state.merging(identifier.map { ["id": String($0)] } ?? [:]) { _, id in id })
            }
            return xml("relationship", attributes: ["name": edge.attribute.rawValue], count: edge.count, offset: edge.offset, children: links)
        }
        let names = (metadata.actions?.success ?? []).filter { projection.isDisclosed && (projection.includesContent || metadataActions.contains($0)) }
        let actions = names.sorted { left, right in left.rawValue < right.rawValue }.map { name in
            let description = projection.includesContent ? metadata.descriptions?[name] : nil
            let state: [String: String?] = [
                "name": name.rawValue, "descriptionError": description?.failure.map(String.init(describing:)), "descriptionState": description?.success.map { $0 == nil ? "absent" : "value" }
            ]
            return xml("action", attributes: state.compactMapValues(\.self), text: description?.success.flatMap(\.self))
        }
        let failures: [(operation: String?, error: AccessibilityError?)] = [
            (nil, node.error), ("actions", metadata.actions?.failure), ("attributeNames", metadata.attributeNames?.failure), ("parameterizedAttributes", metadata.parameterizedAttributeNames?.failure),
            ("rowCount", metadata.rowCount?.failure), ("window", metadata.window?.failure)
        ]
        let errors = failures.compactMap { operation, error in
            error.map { xml("error", attributes: ["operation": operation, "code": $0.code].compactMapValues(\.self), text: projection.includesContent ? String(describing: $0) : nil) }
        }
        let limits = node.limits.map { xml("limit", attributes: ["kind": $0.rawValue]) }
        let identity = ["id": String(index), "depth": String(projection.depth), "source": node.source.rawValue]
        let details = projection.includesContent ? metadata.xml : (attributes: [:], children: [])
        return xml("element", attributes: identity.merging(details.attributes) { first, _ in first }, children: limits + errors + attributes + relationships + actions + details.children)
    }

    private static func xml(_ field: ElementSnapshot<Reference>.Field, identifiers: OrderedSet<Reference>, encoder: JSONEncoder, truncating: Bool) throws(AccessibilityError) -> XMLElement {
        let (state, payload): ([String: String], String?) =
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
        let failed = field.referenceErrors.keys.sorted().map(String.init).joined(separator: " ")
        let facts: [String: String?] = [
            "name": field.name.rawValue, "truncateStrings": truncating ? "true" : nil, "truncated": field.truncated ? "true" : nil, "errorCode": field.error?.code,
            "countErrorCode": field.countError?.code, "failedReferences": failed.isEmpty ? nil : failed
        ]
        return xml("attribute", attributes: state.merging(facts.compactMapValues(\.self)) { _, fact in fact }, count: field.count, offset: field.offset, text: payload)
    }

    private static func xml(_ name: String, attributes: [String: String] = [:], count: Int? = nil, offset: Int = 0, text: String? = nil, children: [XMLElement] = []) -> XMLElement {
        let facts: [String: Int?] = ["count": count, "offset": offset == 0 ? nil : offset]
        return XMLElement(name, attributes: attributes.merging(facts.compactMapValues { $0.map(String.init) }) { _, fact in fact }, text: text, children: children)
    }
}

extension ElementMetadata {
    fileprivate var xml: (attributes: [String: String], children: [XMLElement]) {
        let totals: [String: Int?] = [
            "actionCount": actions?.success?.count, "parameterizedAttributeCount": parameterizedAttributeNames?.success?.count, "rowCount": rowCount?.success,
            "window": window?.success.flatMap(\.self).map(Int.init)
        ]
        let names = (attributeNames?.success ?? []).map { ("attributeName", $0.rawValue) }
        let parameters = (parameterizedAttributeNames?.success ?? []).map { ("parameterizedAttribute", $0.rawValue) }
        func measured<Value>(_ kind: String, _ results: [NSAccessibility.Attribute: Result<Value, AccessibilityError>]) -> [XMLElement] {
            results.sorted { left, right in left.key.rawValue < right.key.rawValue }.map { name, result in
                let facts: [String: String?] = ["name": name.rawValue, "value": result.success.map { "\($0)" }, "code": result.failure?.code]
                return XMLElement(kind, attributes: facts.compactMapValues(\.self))
            }
        }
        let listed = (names + parameters).sorted { left, right in left < right }.map { kind, name in XMLElement(kind, attributes: ["name": name]) }
        return (totals.compactMapValues { $0.map(String.init) }, listed + measured("attributeCount", counts) + measured("settable", writability))
    }
}

extension AccessibilityError {
    fileprivate var code: String? {
        switch cause {
        case .accessibility(let status): String(status.errorCode)
        default: nil
        }
    }
}

extension Hierarchy.Edge {
    fileprivate func slot(_ position: Int) -> [String: String] {
        let observed = field.observation.projected
        let items = observed?.list
        let member = items.map { $0.indices.contains(position) ? $0[position] : nil } ?? observed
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

extension XMLElement {
    fileprivate convenience init(_ name: String, attributes fields: [String: String], text: String? = nil, children: [XMLElement] = []) {
        self.init(name: name)
        let encoded = text?.xmlRepresentation(allowing: .xmlText)
        let encodedFields = fields.flatMap { key, value -> [(String, String)] in
            let entry = value.xmlRepresentation(allowing: .xmlAttribute)
            return [(key, entry.text)] + (entry.encoding.map { [(key + "Encoding", $0)] } ?? [])
        }
        attributes = (encodedFields + (encoded?.encoding.map { [("textEncoding", $0)] } ?? [])).sorted { left, right in left.0 < right.0 }.compactMap { name, value in
            XMLNode.attribute(withName: name, stringValue: value) as? XMLNode
        }
        setChildren((encoded.flatMap { XMLNode.text(withStringValue: $0.text) as? XMLNode }.map { [$0] } ?? []) + children)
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
