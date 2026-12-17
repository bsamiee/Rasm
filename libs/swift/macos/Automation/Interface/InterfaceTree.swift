internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import RegexBuilder
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct InterfaceTree: Encodable, Sendable {
    // --- [TYPES]

    @TaggedDecodable public enum ReadScope: Sendable {
        case application
        case container(ref: Int)
        case menu(ref: Int)
        case rows(ref: Int, from: Int, count: Int)
        case text(ref: Int)
        case menus
    }

    public struct CachedContainers: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case build
            case containers
            case labels
        }

        let build: String?
        let containers: Set<Locator>
        let labels: Set<String>

        public init(build: String? = nil, containers: Set<Locator> = [], labels: Set<String> = []) { (self.build, self.containers, self.labels) = (build, Set(containers.map(\.stored)), labels) }

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                let keys = try fields.decode([String].self, forKey: .containers)
                return try Self(
                    build: fields.decodeIfPresent(String.self, forKey: .build),
                    containers: Set(keys.compactMap { key in Result { () throws(DecodingError) in try Locator(text: key) }[case: \.success] }), labels: fields.decode(Set<String>.self, forKey: .labels)
                )
            }
        }
    }

    struct Pointer: Encodable, Sendable {
        let cursor: DesktopCursor.Shape?
        let draggingFrame: CGRect?
    }

    private enum Node: Encodable, Sendable {
        case container(Container, children: [Self])
        case control(Control, children: [Self])
        case option(Control.Option)

        init(_ container: Container, nested: [Int: [Container]]) {
            let (top, cells) = Self.nest(container.controls, ref: \.ref, parent: \.parent)
            let runs: [Self] = top.chunked { _, next in next.kind == .row }.flatMap { (run: ArraySlice<Control>) -> [Self] in
                run[run.startIndex].kind == .collection ? [Self(run[run.startIndex], cells: cells, rows: run.dropFirst())] : run.map { control in Self(control, cells: cells) }
            }
            self = .container(container, children: runs + (nested[container.ref] ?? []).map { child in Self(child, nested: nested) })
        }

        init(_ control: Control, cells: [Int: [Control]], rows: ArraySlice<Control> = []) {
            self = .control(control, children: (control.options ?? []).map(Self.option) + chain(cells[control.ref] ?? [], rows).map { child in Self(child, cells: cells) })
        }

        static func nest<Item>(_ items: [Item], ref: KeyPath<Item, Int>, parent: KeyPath<Item, Int?>) -> (top: [Item], inner: [Int: [Item]]) {
            let refs = Set(items.map { item in item[keyPath: ref] })
            let (top, inner) = items.partitioned { item in item[keyPath: parent].map { parent in parent != item[keyPath: ref] && refs.contains(parent) } == true }
            return (top, Dictionary(grouping: inner) { item in item[keyPath: parent] ?? item[keyPath: ref] })
        }

        func encode(to encoder: any Encoder) throws(EncodingError) {
            try EncodingError.converting(self, at: encoder.codingPath) {
                let (tag, held, children): (String, any Encodable, [Self]) =
                    switch self {
                    case .container(let container, let nodes): ("container", container, nodes)
                    case .control(let control, let nodes): ("control", control, nodes)
                    case .option(let option): ("option", option, [])
                    }
                var fields = encoder.container(keyedBy: StringCodingKey.self)
                try fields.encode(tag, forKey: .tag)
                try encoder.encodeTaggedPayload(held)
                try fields.encodeIfPresent(children.isEmpty ? nil : children, forKey: "children")
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case sequence
        case elements
        case pointer
    }

    // --- [PROPERTIES]

    public let sequence: Int
    public let containers: [Container]
    let located: [Int: AccessibilityElement.ID]
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    var pointer: Pointer?

    public var controls: [Control] { containers.flatMap(\.controls) }

    // --- [OPERATIONS]

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            let (roots, nested) = Node.nest(containers, ref: \.ref, parent: \.parent)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(sequence, forKey: .sequence)
            try fields.encode(roots.map { root in Node(root, nested: nested) }, forKey: .elements)
            try fields.encodeIfPresent(pointer, forKey: .pointer)
        }
    }
}

// --- [INITIALIZATION] ------------------------------------------------------------------

extension InterfaceTree {
    init(_ snapshot: AccessibilitySnapshot, sequence: Int, locale: Locale = .autoupdatingCurrent, pointer: Pointer? = nil, windowFrameTolerance: CGFloat = 2, ref intern: (Locator) -> Int) {
        let read: [AccessibilityElement.ID: AccessibilityElement] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        let (_, hosts, uncovered) = snapshot.coverage
        let slot = { (window: CGWindowID, offset: Int) in AccessibilityElement.ID(rawValue: ~((Int(window) << (Int.bitWidth - CGWindowID.bitWidth - 1)) + offset)) }
        let placed = { (frame: CGRect, values: [NSAccessibility.Attribute: AttributeValue?]) -> [NSAccessibility.Attribute: AttributeValue] in
            values.compactMapValues(\.self).merging([.position: .point(value: frame.origin), .size: .size(value: frame.size)]) { stated, _ in stated }
        }
        let regions: [(head: AccessibilityElement, members: [(element: AccessibilityElement, line: RecognizedText?)], hosted: Bool)] = uncovered.map { row, menu in
            let members: [(element: AccessibilityElement, line: RecognizedText?)] =
                menu
                ? (snapshot.recognized[row.number] ?? []).filter { line in !line.trailing }.sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
                    .enumerated().map { offset, line in
                        let values = placed(line.frame, [.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .enabled: .bool(value: line.enabled)])
                        return (AccessibilityElement(id: slot(row.number, offset + 1), values: values, window: row.number), line)
                    } : [(AccessibilityElement(id: slot(row.number, 1), values: placed(row.frame, [:]), window: row.number), nil)]
            let listing: AttributeValue = .list(values: members.map { member in .element(id: member.element.id) })
            let host: AccessibilityElement? = hosts[row.number].flatMap { id in read[id] }
            let head: AccessibilityElement =
                host.map { host in host.merging([.children: listing]) }
                ?? AccessibilityElement(
                    id: slot(row.number, 0),
                    values: placed(row.frame, [.role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue), .title: row.title.map(AttributeValue.text(value:)), .children: listing]),
                    window: row.number)
            return (head, members, host != nil)
        }
        let held = read.merging(regions.flatMap { region -> [AccessibilityElement] in [region.head] + region.members.map(\.element) }.keyed(by: \.id)) { _, drawn in drawn }
        let synthesized = Set(regions.flatMap { region in (region.hosted ? [] : [region.head.id]) + region.members.map(\.element.id) })
        let heads = Set(regions.map(\.head.id))
        let roots = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
        let starts = roots.union(snapshot.full.filter { scope in held[scope] != nil }.sorted { first, second in first.rawValue < second.rawValue })
        let recognized: [AccessibilityElement.ID: RecognizedText] = Dictionary(
            regions.flatMap { region in region.members.compactMap { member in member.line.map { line in (member.element.id, line) } } }
        ) { first, _ in first }
        let named = { (element: AccessibilityElement) in element.label(recognized: recognized[element.id]) }
        let places: [(words: [Substring], url: URL)] = OrderedSet(snapshot.documents + snapshot.elements.compactMap { element in element.text(.document).flatMap(URL.init(string:)) }).flatMap { url in
            let path = url.path(percentEncoded: false)
            return [url.lastPathComponent, url.deletingPathExtension().lastPathComponent, path, (path as NSString).abbreviatingWithTildeInPath].map { name in
                (words: name.split(whereSeparator: \.isWhitespace), url: url)
            }
        }.filter { place in !place.words.isEmpty }
        let withheld = { (text: String) -> URL? in
            let shown = text.split(whereSeparator: \.isWhitespace)
            return places.first { place in shown.windows(ofCount: place.words.count).contains { window in window.elementsEqual(place.words) } }?.url
        }
        let traversed: [(id: AccessibilityElement.ID, via: AccessibilityElement.ID?)] = Swift.sequence(
            state: (pending: starts.reversed().map { root in (id: root, via: AccessibilityElement.ID?.none) }, seen: Set<AccessibilityElement.ID>())
        ) { state -> (id: AccessibilityElement.ID, via: AccessibilityElement.ID?)?? in
            state.pending.popLast().map { next in
                let fresh = state.seen.insert(next.id).inserted
                let children: [AccessibilityElement.ID] = fresh ? held[next.id]?.children(paging: snapshot.page) ?? [] : []
                state.pending.append(
                    contentsOf: children.reversed().filter { child in held[child] != nil && !state.seen.contains(child) && !roots.contains(child) }.map { child in (id: child, via: next.id) })
                return fresh ? next : nil
            }
        }.compactMap(\.self)
        let parents: [AccessibilityElement.ID: AccessibilityElement.ID] = held.compactMapValues { element in
            let direct = element.values[.parent]?.element.flatMap { parent in held[parent].flatMap { parent in parent.role == .application ? nil : parent.id } }
            let host =
                element.role == .sheet || element.role == .popover || element.role == .drawer
                ? element.values[.window]?.element.flatMap { window in window != element.id ? held[window]?.id : nil } : nil
            return direct ?? host
        }.merging(traversed.compactMap { entry in entry.via.map { via in (entry.id, via) } }) { stated, _ in stated }
        let ancestry = { (id: AccessibilityElement.ID) in Swift.sequence(first: id) { child in parents[child] }.prefix(held.count) }
        let kinds: [AccessibilityElement.ID: Container.Kind] = held.compactMapValues { element in element.containerKind(root: roots.contains(element.id), in: snapshot) }
        let lineage: [AccessibilityElement.ID: (owner: AccessibilityElement.ID?, inner: [AccessibilityElement.ID])] = held.mapValues { element in
            let chain = ancestry(element.id).dropFirst()
            let owner: AccessibilityElement.ID? = chain.first { scope in kinds[scope] != nil }
            return (owner, chain.prefix { scope in scope != owner })
        }
        let owners = { (id: AccessibilityElement.ID) in Swift.sequence(first: id) { scope in lineage[scope]?.owner }.prefix(held.count) }
        let scoped: [(element: AccessibilityElement, kind: Container.Kind)] = traversed.compactMap { entry in held[entry.id].flatMap { element in kinds[entry.id].map { kind in (element, kind) } } }
        let ancestorScopes: [AccessibilityElement] = OrderedSet(scoped.flatMap { item in owners(item.element.id).dropFirst() }).compactMap { id in held[id] }
        let (regularScopes, barScopes) = (scoped.map(\.element) + ancestorScopes).uniqued(on: \.id).partitioned { element in lineage[element.id]?.owner == nil && snapshot.bars[element.id] != nil }
        let families: [[AccessibilityElement]] =
            Array(Dictionary(grouping: regularScopes) { (element: AccessibilityElement) -> AccessibilityElement.ID? in lineage[element.id]?.owner }.values) + (barScopes.isEmpty ? [] : [barScopes])
        let steps: [AccessibilityElement.ID: Locator.Step] = Dictionary(
            uniqueKeysWithValues: families.flatMap { (siblings: [AccessibilityElement]) -> Zip2Sequence<[AccessibilityElement.ID], [Locator.Step]> in
                let (unanchored, anchored) = siblings.partitioned { element in snapshot.anchors[element.id] != nil }
                let reserved = Set(anchored.compactMap { element in snapshot.anchors[element.id]?.locator.steps.last })
                let identities: [(role: NSAccessibility.Role, keys: [Locator.Step.Key])] = unanchored.map { (element: AccessibilityElement) in
                    element.identify(by: named(element), reached: snapshot.bars[element.id], withholding: withheld)
                }
                return zip(unanchored.map(\.id), Locator.Step.distinguish(identities, reserved: reserved))
            })
        let locatorOf = { (id: AccessibilityElement.ID) -> Locator in
            let trail: [AccessibilityElement.ID] = Array(owners(id))
            let anchored = trail.firstIndex { scope in snapshot.anchors[scope] != nil }
            let base: [Locator.Step] = anchored.flatMap { index in snapshot.anchors[trail[index]]?.locator.steps } ?? []
            let suffix: [AccessibilityElement.ID] = anchored.map { index in Array(trail[..<index].reversed()) } ?? trail.reversed()
            return Locator(steps: base + suffix.compactMap { scope in steps[scope] })
        }
        let scopes: OrderedDictionary<AccessibilityElement.ID, (element: AccessibilityElement, kind: Container.Kind, locator: Locator, ref: Int)> = OrderedDictionary(
            uniqueKeysWithValues: scoped.map { element, kind in
                let locator = locatorOf(element.id)
                return (element.id, (element: element, kind: kind, locator: locator, ref: intern(locator)))
            })
        let ancestorRefs: [AccessibilityElement.ID: Int] = Dictionary(
            uniqueKeysWithValues: ancestorScopes.filter { scope in scopes[scope.id] == nil }.map { scope in (scope.id, intern(locatorOf(scope.id))) })
        let contents: [AccessibilityElement] = traversed.compactMap { entry in kinds[entry.id] == nil ? held[entry.id] : nil }
        let titles = Set(snapshot.elements.compactMap { element in element.values[.titleUIElement]?.element.flatMap { title in title == parents[element.id] ? nil : title } })
        let operable = contents.filter { member in !titles.contains(member.id) }
        let unit = Regex {
            ZeroOrMore(.whitespace)
            FloatingPointFormatStyle<Double>(locale: locale)
            ZeroOrMore(.whitespace)
            CharacterClass(.digit, .whitespace, .anyOf(".,+-")).inverted
        }
        let measured = Set(operable.filter { member in member.text(.value)?.prefixMatch(of: unit) != nil }.map(\.id))
        let sections: [AccessibilityElement.ID: String] = Dictionary(
            snapshot.elements.flatMap(\.sections).compactMap { section in section.description.isEmpty ? nil : (section.object, section.description) }
        ) { first, _ in first }
        let own: [AccessibilityElement.ID: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in member.controlKind(measured: measured.contains(member.id), recognized: recognized[member.id]).map { kind in (member.id, kind) } })
        let lists: [AccessibilityElement.ID: [AccessibilityElement.ID]] = Dictionary(
            uniqueKeysWithValues: operable.filter { member in own[member.id] == .collection }.map { list in (list.id, list.members(in: held, paging: snapshot.page)) })
        let indexed: [AccessibilityElement.ID: Int] = Dictionary(lists.flatMap { list, members -> [(AccessibilityElement.ID, Int)] in held[list]?.indices(of: members, in: held) ?? [] }) { first, _ in
            first
        }
        let classes = own.merging(lists.values.joined().map { item in (item, held[item]?.position == nil ? own[item] ?? .row : .row) }) { _, row in row }
        let shownTabs = Set(operable.filter { member in member.role == .tabGroup }.compactMap { group in group.values[.value]?.element })
        let separators = Set(operable.filter { member in member.role == .menuItem && member.flag(.enabled) == false && member.elementChildren.isEmpty && named(member) == nil }.map(\.id))
        let separated = Set(
            Set(separators.compactMap { separator in parents[separator] }).flatMap { menu in
                (held[menu]?.elementChildren ?? []).adjacentPairs().compactMap { before, after in separators.contains(before) ? after : nil }
            })
        let placements: [(element: AccessibilityElement, inner: [AccessibilityElement.ID], parent: AccessibilityElement.ID?, consumer: AccessibilityElement.ID?)] = operable.map { member in
            let inner = lineage[member.id]?.inner ?? []
            let parent = classes[member.id] == .row && inner.first.flatMap { scope in classes[scope] } == .collection ? inner.first : inner.first { scope in classes[scope] == .row }
            let staticLabel = member.role == .staticText && own[member.id] == .label
            let consumer = inner.first { scope in
                classes[scope] == .measure || (classes[scope] == .choice && (held[scope]?.role == .popUpButton || held[scope]?.role == .comboBox)) || held[scope]?.role == .scrollBar
                    || (staticLabel && (classes[scope] == .action || classes[scope] == .toggle || classes[scope] == .item))
            }
            return (member, inner, parent, consumer)
        }
        let beneath = Dictionary(grouping: placements, by: \.parent)
        let inside = Dictionary(grouping: placements, by: \.consumer)
        let webLabel = { (placed: (element: AccessibilityElement, inner: [AccessibilityElement.ID], parent: AccessibilityElement.ID?, consumer: AccessibilityElement.ID?)) -> Bool in
            classes[placed.element.id] == .label && lineage[placed.element.id]?.owner.flatMap { owner in scopes[owner]?.kind } == .web
        }
        let classified = placements.compactMap { placed in
            placed.consumer == nil && !webLabel(placed) ? classes[placed.element.id].map { kind in (element: placed.element, inner: placed.inner, parent: placed.parent, kind: kind) } : nil
        }
        let candidates: [AccessibilityElement] = classified.filter(\.element.statesSelection).map(\.element)
        let grouped: [AccessibilityElement.ID: [AccessibilityElement]] = Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }
        let sets: [[AccessibilityElement]] = grouped.values.flatMap { siblings -> [[AccessibilityElement]] in
            let selectable: [AccessibilityElement] = siblings.filter { element in element.role == .radioButton || element.subrole == .segment }
            return selectable.chunked { first, next in first.role == next.role && first.subrole == next.subrole }.filter { run in run.count >= 2 }.map(Array.init)
        }
        let leaders = Dictionary(sets.compactMap { set in set.first.map { leader in (leader.id, set) } }) { first, _ in first }
        let followers = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries = classified.filter { entry in !followers.contains(entry.element.id) }.compactMap { element, inner, parent, kind in
            let label: Control.Label? =
                switch kind {
                case .label: element.labelled(.value) ?? named(element)
                case .row: element.rowLabel(over: (beneath[element.id] ?? []).map(\.element), in: held)
                case .action, .toggle, .item:
                    { () -> Control.Label? in
                        let direct: Control.Label? = named(element) ?? element.caption(in: held)
                        let childText: Control.Label? = (inside[element.id] ?? []).firstNonNil { child in child.element.labelled(.value) }
                        return direct ?? childText ?? element.labelled(.value) ?? element.labelled(.roleDescription)
                    }()
                case .choice, .collection, .number, .measure, .text, .color, .date, .region:
                    named(element) ?? element.caption(in: held) ?? element.labelled(element.role == .staticText ? .value : .roleDescription)
                }
            let set: [AccessibilityElement]? = leaders[element.id]
            return kind == .label && label == nil ? nil : (element: element, inner: inner, parent: parent, kind: set.map { _ in Control.Kind.choice } ?? kind, set: set, label: label)
        }
        let addressed = OrderedDictionary(grouping: entries) { entry in lineage[entry.element.id]?.owner ?? entry.element.id }.flatMap { owner, group in
            let container = scopes[owner]?.locator ?? Locator(steps: [])
            let keyed = group.map { entry in
                entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in Locator.Step(role: .element(entry.element.role ?? .unknown), key: key) }
            }
            let counts = Dictionary(keyed.compactMap { step in step.map { step in (step, 1) } }, uniquingKeysWith: +)
            let distinct = Locator.Step.distinguish(
                zip(group, keyed).map { entry, step in
                    let section = step.flatMap { step in counts[step, default: 0] > 1 ? sections[entry.element.id] : nil }
                    return entry.element.identify(
                        by: section.flatMap { section in entry.label.map { label in Control.Label(text: "\(section) \(label.text)", source: label.source) } } ?? entry.label, withholding: withheld)
                })
            return zip(group, distinct.map(container.appending)).map { entry, locator in (owner: owner, entry: entry, locator: locator, ref: intern(locator)) }
        }
        let refs = Dictionary(scopes.map { id, scope in (id, scope.ref) } + ancestorRefs.map { id, ref in (id, ref) } + addressed.map { address in (address.entry.element.id, address.ref) }) {
            first, _ in first
        }
        let focus = { (element: AccessibilityElement) -> Bool? in element.flag(.focused) == true || snapshot.focused == element.id ? true : nil }
        let runs = { (element: AccessibilityElement) -> [Control.Run]? in snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) } }
        let built: [(owner: AccessibilityElement.ID, control: Control, located: [(ref: Int, element: AccessibilityElement.ID)])] = addressed.map { owner, entry, locator, ref in
            let element = entry.element
            let role = element.role ?? .unknown
            let characters: Int? = element.values[.numberOfCharacters]?.integer
            let (item, row, counted, total): (AccessibilityElement?, AccessibilityElement?, Int?, Int?) =
                switch entry.kind {
                case .item: (element, nil, nil, nil)
                case .row: (nil, element, nil, nil)
                case .text: (nil, nil, characters, nil)
                case .collection: (nil, nil, nil, element.rows ?? (role == .list ? element.children.count : lists[element.id]?.count))
                case .action, .toggle, .choice, .number, .measure, .color, .date, .region, .label: (nil, nil, nil, nil)
                }
            let children = element.elementChildren.compactMap { child in held[child] }
            let opened = children.firstIndex { child in child.role == .menu }.map { (index: Int) -> (ref: Int, element: AccessibilityElement.ID) in
                let identities = children.map { child in child.identify(by: named(child), withholding: withheld) }
                return (ref: intern(locator.appending(Locator.Step.distinguish(identities)[index])), element: children[index].id)
            }
            let offered: [AccessibilityElement] =
                switch (entry.set, role) {
                case (let members?, _): members
                case (nil, .tabGroup): element.tabs(in: held)
                case (nil, .radioGroup): children
                case (nil, .popUpButton), (nil, .comboBox):
                    (inside[element.id] ?? []).map(\.element).filter { option in option.elementChildren.isEmpty && option.role != .button && option.optionText(recognized: recognized[option.id]) != nil
                    }
                case (nil, _): []
                }
            let listed = offered.map { option in (element: option, text: option.optionText(recognized: recognized[option.id])) }
            let optionRefs = Locator.Step.distinguish(
                listed.map { option in
                    (role: option.element.role ?? .unknown, keys: option.text.flatMap { text in Locator.Step.Key.label(folding: text, withholding: withheld) }.map { key in [key] } ?? [])
                }
            ).map { step in intern(locator.appending(step)) }
            let options = zip(listed, optionRefs).compactMap { option, ref in option.text.map { text in Control.Option(label: text, ref: ref, help: option.element.text(.help)) } }
            let chosen =
                listed.first { option in option.element.statesSelection && (option.element.values[.value]?.number == 1 || option.element.flag(.selected) == true) }
                ?? (role == .popUpButton ? element.text(.value).flatMap { text in listed.first { option in option.text == text } } : nil)
            let scroll: Control.Scroll? = parents[element.id].flatMap { parent in held[parent]?.scroll(in: held) }
            let stated = element.visibleValue(scrollable: scroll?.verticalScrollBar != nil || scroll?.horizontalScrollBar != nil).flatMap { value in value.elements.isEmpty ? value : nil }
            let value: AttributeValue? =
                switch (entry.kind, element.subrole) {
                case (_, .secureTextField): nil
                case (.toggle, _): stated ?? .bool(value: false)
                case (.choice, _): chosen?.text.map(AttributeValue.text(value:)) ?? stated
                case (.measure, _): stated ?? (inside[element.id] ?? []).firstNonNil { unit in unit.element.text(.value) }.map(AttributeValue.text(value:))
                case (.action, _), (.collection, _), (.row, _), (.number, _), (.text, _), (.color, _), (.date, _), (.item, _), (.region, _), (.label, _):
                    entry.kind.traits.holdsValueAttribute ? stated : nil
                }
            let mark = item?.text(.menuItemMarkChar)
            let attributed: Control.Evidence?? = element.flag(.selected).map { selected in selected ? .attribute : nil }
            let selected: Control.Evidence? =
                switch entry.kind {
                case .item where role == .menuItem: mark.map { _ in .marked }
                case .row: attributed.flatMap(\.self)
                case .action, .toggle, .choice, .collection, .number, .measure, .text, .color, .date, .item, .region, .label:
                    attributed ?? (shownTabs.contains(element.id) ? Control.Evidence.marked : nil)
                }
            let opensMenu = opened != nil || element.opensPopup || role == .comboBox
            let unstated = entry.kind.traits.defaultActions.union([NSAccessibility.Action.raise, .scrollToVisibleAction] + (opensMenu ? [] : [.showMenu]))
            let actions = element.actions.filter { action in !unstated.contains(action) }.map { action in element.descriptions[action] ?? action.rawValue }
            let expandable = opensMenu || element.values[.linkedUIElements]?.elements.isEmpty == false || row != nil || role == .disclosureTriangle
            let disclosable = beneath[element.id]?.contains { cell in cell.element.role == .disclosureTriangle } == true
            let disclosed: Bool? = row?.flag(.disclosing).flatMap { open in open || disclosable ? open : nil }
            let frames = (entry.set ?? [element]).compactMap { shown in
                let areas = ancestry(shown.id).dropFirst().compactMap { scope in held[scope] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
                return shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }.flatMap { visible in visible.isEmpty ? nil : visible }
            }
            let labels = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != entry.label?.text }
            let presentation = Control.Presentation(
                label: entry.label, labels: labels.isEmpty ? nil : labels, section: ancestry(element.id).prefix { scope in scope != entry.parent }.firstNonNil { scope in sections[scope] },
                help: entry.set == nil ? element.text(.help) : nil, frame: frames.reduce(CGRect?.none) { bound, frame in bound?.union(frame) ?? frame })
            let interaction = Control.Interaction(
                value: value, enabled: element.flag(.enabled), focused: focus(element), selected: selected, options: options.isEmpty ? nil : options,
                range: [Control.Kind.number, .measure].contains(entry.kind) ? element.valueRange : nil, opens: opened?.ref, opensPopup: element.opensPopup ? true : nil,
                popup: element.text(.popupValue).flatMap(Control.Popup.init(rawValue:)), expanded: expandable ? element.flag(.expanded) ?? disclosed : nil, actions: actions.isEmpty ? nil : actions,
                alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil, invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)),
                required: element.flag(.required) == true ? true : nil, current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)))
            let column = ([element] + entry.inner.compactMap { scope in held[scope] }).filter { scope in scope.role == .cell }.firstNonNil { cell -> String? in
                let table = ancestry(cell.id).dropFirst().firstNonNil { scope in held[scope]?.values[.columns]?.elements }
                let header: AccessibilityElement? =
                    switch (table, cell.values[.columnIndexRange]?.range) {
                    case (let columns?, let range?) where columns.indices.contains(range.location): held[columns[range.location]]?.values[.header]?.element.flatMap { header in held[header] }
                    case (.some, .some), (nil, _), (_, nil): nil
                    }
                return header.flatMap(named)?.text ?? cell.text(.header)
            }
            let collection = Control.Collection(
                level: row?.values[.disclosureLevel]?.integer, index: row.flatMap { row in row.values[.index]?.integer ?? indexed[row.id] }, parent: entry.parent.flatMap { parent in refs[parent] },
                disclosedBy: element.values[.disclosedByRow]?.element.flatMap { disclosing in refs[disclosing] }, total: total, sort: element.sort, column: column, scroll: scroll)
            let editable = [Control.Kind.text, .measure, .date].contains(entry.kind) || (entry.kind == .choice && role == .comboBox)
            let ranges =
                editable
                ? (element.values[.selectedTextRanges]?.list ?? element.values[.selectedTextRange].map { range in [range] } ?? []).compactMap(\.range).compactMap { range -> Control.TextRange? in
                    let (location, limit) = (max(0, range.location), characters ?? .max)
                    return location <= limit ? Control.TextRange(location: location, length: min(max(0, range.length), limit - location)) : nil
                } : []
            let text = Control.Text(
                placeholder: element.text(.placeholderValue), selectedTextRanges: ranges.isEmpty ? nil : ranges, numberOfCharacters: counted,
                insertionPointLineNumber: editable ? element.values[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line } : nil,
                runs: element.subrole == .secureTextField ? nil : runs(element))
            let menu = Control.Menu(
                mark: mark, shortcut: item?.shortcut, separated: separated.contains(element.id) ? true : nil,
                alternate: element.values[.menuItemPrimaryUIElement]?.element.flatMap { primary in primary == element.id ? nil : refs[primary] })
            let control = Control(
                ref: ref, locator: locator, kind: entry.kind, role: role, subrole: element.subrole, presentation: presentation, interaction: interaction, menu: menu, collection: collection, text: text
            )
            return (
                owner: owner, control: control,
                located: [(ref: ref, element: element.id)] + zip(optionRefs, listed).map { ref, option in (ref: ref, element: option.element.id) } + (opened.map { opened in [opened] } ?? [])
            )
        }
        let claimed = titles.union(placements.filter { placed in placed.consumer != nil || (classes[placed.element.id] != nil && !webLabel(placed)) }.map(\.element.id))
        let owned: [AccessibilityElement.ID: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { controls in controls.map(\.control) }
        let truncated = Set(snapshot.truncated)
        let rows: [CGWindowID: InstanceState.Window] = snapshot.windows.keyed(by: \.number)
        let members: [AccessibilityElement.ID?: [AccessibilityElement]] = Dictionary(grouping: contents) { element in lineage[element.id]?.owner }
        let popUpLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        let assembled: [Container] = scopes.values.map { element, kind, locator, ref in
            let inner: [AccessibilityElement] = members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let enclosing: InstanceState.Window? = frame.flatMap { rect in
                snapshot.windows.filter { row in
                    row.onScreen && row.layer >= popUpLevel && abs(row.frame.width - rect.width) <= windowFrameTolerance && abs(row.frame.height - rect.height) <= windowFrameTolerance
                }.min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
            }
            let owning: CGWindowID? = owners(element.id).firstNonNil { scope in held[scope]?.window ?? snapshot.anchors[scope]?.window }
            let window: CGWindowID? = kind == .menu ? enclosing?.number ?? owning : owning ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in rows[number] }
            let modal: Bool = element.flag(.modal) == true || kind == .sheet
            let button = { (attribute: NSAccessibility.Attribute) -> Int? in element.values[attribute]?.element.flatMap { id in refs[id] } }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap(button)
            return Container(
                ref: ref, locator: locator, kind: kind, title: named(element)?.text ?? snapshot.anchors[element.id]?.title, help: element.text(.help),
                document: element.text(.document).flatMap(URL.init(string:)), edited: element.values[.closeButton]?.element.flatMap { close in held[close]?.flag(.edited) },
                fullScreen: element.flag(.fullScreen), minimized: element.flag(.minimized) ?? row?.minimized, loaded: element.flag(.loaded), loadingProgress: element.values[.loadingProgress]?.number,
                window: window, frame: frame, layer: row?.layer, closed: kind == .menu && frame == nil, modal: modal, prompting: modal && (kind.isPrompting || frame != nil), focused: focus(element),
                parent: lineage[element.id]?.owner.flatMap { owner in refs[owner] } ?? snapshot.anchors[element.id]?.parent, default: button(.defaultButton), cancel: button(.cancelButton),
                close: button(.closeButton), windowButtons: buttons.isEmpty ? nil : buttons,
                text: inner.filter { member in member.role == .staticText && member.worded && !claimed.contains(member.id) }.compactMap { member in member.text(.value) }, runs: runs(element),
                truncated: truncated.contains(element.id) || inner.contains { member in truncated.contains(member.id) }, opaque: heads.contains(element.id) && kind != .menu,
                controls: owned[element.id] ?? [])
        }
        let (addressable, drawn) = (scopes.map { id, scope in (ref: scope.ref, element: id) } + built.flatMap(\.located)).partitioned { entry in synthesized.contains(entry.element) }
        self.init(
            sequence: sequence, containers: assembled, located: Dictionary(addressable.map { entry in (entry.ref, entry.element) }) { first, _ in first },
            drawn: Dictionary(
                drawn.compactMap { entry -> (Int, (window: CGWindowID, frame: CGRect))? in
                    switch (held[entry.element]?.window, held[entry.element]?.frame) {
                    case (let window?, let frame?): (entry.ref, (window, frame))
                    case (nil, _), (_, nil): nil
                    }
                }
            ) { first, _ in first }, pointer: pointer)
    }
}
