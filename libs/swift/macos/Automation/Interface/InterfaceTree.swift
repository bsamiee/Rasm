internal import AccessibilityControl
internal import Algorithms
internal import AppKit
internal import CasePathsCore
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import RegexBuilder
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct InterfaceTree: Encodable, Sendable {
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

        public let build: String?
        public let containers: Set<Locator>
        public let labels: Set<String>

        public init(build: String? = nil, containers: Set<Locator> = [], labels: Set<String> = []) { (self.build, self.containers, self.labels) = (build, Set(containers.map(\.stored)), labels) }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            build = try fields.decode(forKey: .build)
            containers = try Set(fields.decode([String].self, forKey: .containers).compactMap { try? Locator(text: $0) })
            labels = try fields.decode(forKey: .labels, as: Set<String>.self, default: [])
        }
    }

    public struct Pointer: Encodable, Sendable {
        public let cursor: DesktopCursor.Shape?
        public let draggingFrame: CGRect?
    }

    @TaggedEncodable fileprivate enum Node: Sendable {
        case container(Container, children: [Self]?)
        case control(Control, children: [Self]?)
        case option(Control.Option)

        init(_ container: Container, nested: [Int: [Container]]) {
            let (top, cells) = Self.nest(container.controls, ref: \.ref, parent: \.parent)
            let controls = top.map { Self($0, cells: cells) }
            let children = controls + (nested[container.ref] ?? []).map { child in Self(child, nested: nested) }
            self = .container(container, children: children.nonEmpty)
        }

        init(_ control: Control, cells: [Int: [Control]]) {
            let children = (control.options ?? []).map(Self.option) + (cells[control.ref] ?? []).map { child in Self(child, cells: cells) }
            self = .control(control, children: children.nonEmpty)
        }

        static func nest<Item>(_ items: [Item], ref: KeyPath<Item, Int>, parent: KeyPath<Item, Int?>) -> (top: [Item], inner: [Int: [Item]]) {
            let unique = Dictionary(omittingRepeatedKeysIn: items.indices.lazy.map { (items[$0][keyPath: ref], $0) })
            let parents = unique.compactMapValues { items[$0][keyPath: parent] }.rooted
            let (top, inner) = items.partitioned { item in parents[item[keyPath: ref]].map(unique.keys.contains) == true }
            return (top, Dictionary(grouping: inner) { item in parents[item[keyPath: ref]] ?? item[keyPath: ref] })
        }
    }

    private enum CodingKeys: CodingKey {
        case sequence
        case elements
        case pointer
    }

    public let sequence: Int
    public let containers: [Container]
    let located: [Int: ElementID]
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    public internal(set) var pointer: Pointer?

    public var controls: [Control] { containers.flatMap(\.controls) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let (roots, nested) = Node.nest(containers, ref: \.ref, parent: \.parent)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(roots.map { root in Node(root, nested: nested) }, forKey: .elements)
        try fields.encodeIfPresent(pointer, forKey: .pointer)
    }
}

extension InterfaceTree {
    init(
        _ snapshot: AccessibilitySnapshot, sequence: Int, locale: Locale = .autoupdatingCurrent, account: [(name: String, owner: URL)] = Locator.PrivateNames.account, pointer: Pointer? = nil,
        windowFrameTolerance: CGFloat = SessionPolicy().windowFrameMatchTolerance, filePanelButtonIdentifiers: [NSAccessibility.Attribute: String] = SessionPolicy().filePanelButtonIdentifiers,
        retaining: (container: Int, controls: [ElementID: Control])? = nil, ref intern: (Locator) -> Int
    ) {

        // --- [SNAPSHOT]

        let lost = Set(snapshot.elements.lazy.filter(\.invalidated).map(\.id))
        let samples = snapshot.elements.filter { !lost.contains($0.id) }
        let read: [ElementID: ElementSnapshot<ElementID>] = samples.keyed(by: \.id) { _, first, next in first.withholding >= next.withholding ? first : next }
        let (_, hosts, uncovered) = snapshot.coverage(within: windowFrameTolerance)
        let slot = { (window: CGWindowID, offset: Int) in ElementID(rawValue: ~((Int(window) << (Int.bitWidth - CGWindowID.bitWidth - 1)) + offset)) }
        let placed = { (frame: CGRect, values: [NSAccessibility.Attribute: AttributeValue<ElementID>?]) -> [NSAccessibility.Attribute: AttributeValue<ElementID>] in
            values.compactMapValues(\.self).merging([.position: .point(value: frame.origin), .size: .size(value: frame.size)]) { stated, _ in stated }
        }
        let regions: [(head: ElementSnapshot<ElementID>, members: [(element: ElementSnapshot<ElementID>, line: RecognizedText?)], hosted: Bool)] = uncovered.map { row, menu in
            let members: [(element: ElementSnapshot<ElementID>, line: RecognizedText?)] =
                menu
                ? (snapshot.recognized[row.number] ?? []).filter { line in !line.trailing }.sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
                    .enumerated().map { offset, line in
                        let values = placed(line.frame, [.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .enabled: .bool(value: line.enabled)])
                        return (ElementSnapshot<ElementID>(id: slot(row.number, offset + 1), values: values, metadata: .init(window: .success(row.number))), line)
                    } : [(ElementSnapshot<ElementID>(id: slot(row.number, 1), values: placed(row.frame, [:]), metadata: .init(window: .success(row.number))), nil)]
            let listing: AttributeValue<ElementID> = .list(values: members.map { member in .element(id: member.element.id) })
            let host: ElementSnapshot<ElementID>? = hosts[row.number].flatMap { id in read[id] }
            let head: ElementSnapshot<ElementID> =
                host.map { host in host.merging([.children: listing]) }
                ?? ElementSnapshot<ElementID>(
                    id: slot(row.number, 0),
                    values: placed(
                        row.frame, [.role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue), .title: row.title.map(AttributeValue<ElementID>.text(value:)), .children: listing]),
                    metadata: .init(window: .success(row.number)))
            return (head, members, host != nil)
        }
        let held = read.merging(regions.flatMap { region -> [ElementSnapshot<ElementID>] in [region.head] + region.members.map(\.element) }.keyed(by: \.id)) { _, drawn in drawn }
        let synthesized = Set(regions.flatMap { region in (region.hosted ? [] : [region.head.id]) + region.members.map(\.element.id) })
        let heads = Set(regions.map(\.head.id))
        let roots = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
        let starts = roots.union(snapshot.full.filter { scope in held[scope] != nil }.sorted { first, second in first.rawValue < second.rawValue })
        let recognized: [ElementID: RecognizedText] = Dictionary(regions.flatMap { region in region.members.compactMap { member in member.line.map { line in (member.element.id, line) } } }) {
            first, _ in first
        }
        let named = { (element: ElementSnapshot<ElementID>) in element.label(recognized: recognized[element.id]) }
        let names = Locator.PrivateNames(documents: OrderedSet(snapshot.documents + samples.compactMap(\.document)), account: account)

        // --- [HIERARCHY]

        let traversed: [(id: ElementID, via: ElementID?)] = Swift.sequence(state: (pending: starts.reversed().map { root in (id: root, via: ElementID?.none) }, seen: Set<ElementID>())) {
            state -> (id: ElementID, via: ElementID?)?? in
            state.pending.popLast().map { next in
                let fresh = state.seen.insert(next.id).inserted
                let children: [ElementID] =
                    fresh && (held[next.id]?.canDisclose == true || synthesized.contains(next.id)) ? snapshot.hosted[next.id] ?? held[next.id]?.children(paging: snapshot.page) ?? [] : []
                state.pending.append(
                    contentsOf: children.reversed().filter { child in held[child] != nil && !state.seen.contains(child) && !roots.contains(child) }.map { child in (id: child, via: next.id) })
                return fresh ? next : nil
            }
        }.compactMap(\.self)
        let routes = Dictionary(uniqueKeysWithValues: traversed.compactMap { entry in entry.via.map { (entry.id, $0) } })
        let hostsByChild = Dictionary(omittingRepeatedKeysIn: snapshot.hosted.flatMap { host, children in children.map { ($0, host) } })
        let proposed: [ElementID: ElementID] = held.compactMapValues { element in
            let direct = element.values[.parent]?.element.flatMap { parent in held[parent].flatMap { parent in parent.role == .application ? nil : parent.id } }
            let host =
                element.role == .sheet || element.role == .popover || element.role == .drawer
                ? element.values[.window]?.element.flatMap { window in window != element.id ? held[window]?.id : nil } : nil
            return hostsByChild[element.id] ?? direct ?? host
        }.merging(routes) { stated, _ in stated }
        let valid = proposed.rooted
        let parents = valid.merging(routes) { stated, _ in stated }
        let ancestry = { (id: ElementID) in Swift.sequence(first: id) { child in parents[child] }.prefix(held.count) }
        let kinds: [ElementID: Container.Kind] = held.compactMapValues { element in element.containerKind(root: roots.contains(element.id), in: snapshot) }
        let lineage: [ElementID: (owner: ElementID?, inner: [ElementID])] = held.mapValues { element in
            let chain = ancestry(element.id).dropFirst()
            let owner: ElementID? = chain.first { scope in kinds[scope] != nil }
            return (owner, chain.prefix { scope in scope != owner })
        }
        let owners = { (id: ElementID) in Swift.sequence(first: id) { scope in lineage[scope]?.owner }.prefix(held.count) }
        let scoped: [(element: ElementSnapshot<ElementID>, kind: Container.Kind)] = traversed.compactMap { entry in
            held[entry.id].flatMap { element in kinds[entry.id].map { kind in (element, kind) } }
        }
        let ancestorScopes: [ElementSnapshot<ElementID>] = OrderedSet(scoped.flatMap { item in owners(item.element.id).dropFirst() }).compactMap { id in held[id] }

        // --- [LOCATORS]

        let anchors = snapshot.anchors.filter { id, anchor in
            let owner = lineage[id]?.owner
            let role = held[id]?.role
            switch (role, anchor.locator.steps.last?.role, owner) {
            case (_, nil, _): return false
            case (let role?, let prior?, _) where prior != .element(role): return false
            case (.window, _, _) where held[id]?.window.map({ anchor.window != nil && anchor.window != $0 }) == true: return false
            case (_, _, let owner?): return snapshot.anchors[owner]?.locator.steps.elementsEqual(anchor.locator.steps.dropLast()) == true
            default: return true
            }
        }
        let (regularScopes, barScopes) = (scoped.map(\.element) + ancestorScopes).uniqued(on: \.id).partitioned { element in lineage[element.id]?.owner == nil && snapshot.bars[element.id] != nil }
        let regularFamilies = Dictionary(grouping: regularScopes) { element in lineage[element.id]?.owner }
        let families = Array(regularFamilies.values) + [barScopes].filter { !$0.isEmpty }
        let retained = Dictionary(grouping: anchors.filter { id, _ in held[id] == nil }, by: { Array($0.value.locator.steps.dropLast()) })
        let steps: [ElementID: Locator.Step] = Dictionary(
            uniqueKeysWithValues: families.flatMap { (siblings: [ElementSnapshot<ElementID>]) -> Zip2Sequence<[ElementID], [Locator.Step]> in
                let (unanchored, anchored) = siblings.partitioned { anchors[$0.id] != nil }
                let parent = siblings.first.flatMap { lineage[$0.id]?.owner }
                let prior = parent.map { anchors[$0].flatMap { retained[$0.locator.steps] } } ?? retained[[]]
                let reserved = Set(anchored.compactMap { anchors[$0.id]?.locator.steps.last }).union(prior?.compactMap { $0.value.locator.steps.last } ?? [])
                let identities: [(role: NSAccessibility.Role, keys: [Locator.Step.Key])] = unanchored.map { (element: ElementSnapshot<ElementID>) in
                    element.identify(by: named(element), reached: snapshot.bars[element.id], withholding: names)
                }
                return zip(unanchored.map(\.id), Locator.Step.distinguish(identities, reserved: reserved))
            })
        let locatorOf = { (id: ElementID) -> Locator in
            let trail = Array(owners(id))
            let base = trail.last.flatMap { anchors[$0]?.locator.steps ?? steps[$0].map { [$0] } } ?? []
            let suffix = trail.dropLast().reversed().compactMap { steps[$0] ?? anchors[$0]?.locator.steps.last }
            return Locator(steps: base + suffix)
        }
        let scopes: OrderedDictionary<ElementID, (element: ElementSnapshot<ElementID>, kind: Container.Kind, locator: Locator, ref: Int)> = OrderedDictionary(
            uniqueKeysWithValues: scoped.map { element, kind in
                let locator = locatorOf(element.id)
                return (element.id, (element: element, kind: kind, locator: locator, ref: intern(locator)))
            })
        let ancestorRefs: [ElementID: Int] = Dictionary(uniqueKeysWithValues: ancestorScopes.filter { scope in scopes[scope.id] == nil }.map { scope in (scope.id, intern(locatorOf(scope.id))) })

        // --- [CLASSIFICATION]

        let contents = Array(traversed.lazy.filter { kinds[$0.id] == nil }.compactMap { held[$0.id] })
        let titles = Set(
            traversed.compactMap { entry -> ElementID? in
                let owner = scopes[entry.id]?.element.id ?? lineage[entry.id]?.owner
                return switch held[entry.id]?.values[.titleUIElement]?.element {
                case let title? where title != entry.id && title != parents[entry.id] && lineage[title]?.owner == owner: title
                default: nil
                }
            })
        let operable = contents.filter { member in !titles.contains(member.id) }
        let unit = Regex {
            ZeroOrMore(.whitespace)
            FloatingPointFormatStyle<Double>(locale: locale)
            ZeroOrMore(.whitespace)
            CharacterClass(.digit, .whitespace, .anyOf(".,+-")).inverted
        }
        let sections: [ElementID: (name: String, source: ElementID)] = Dictionary(
            samples.filter { read[$0.id]?.canDisclose == true }.flatMap { sample in
                sample.sections.compactMap { section in section.object.flatMap { object in section.description?.nonEmpty.map { (object, (name: $0, source: sample.id)) } } }
            }
        ) { first, _ in first }
        let own: [ElementID: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in
                let measured = member.contentValue?.string?.prefixMatch(of: unit) != nil
                return member.controlKind(measured: measured, recognized: recognized[member.id]).map { (member.id, $0) }
            })
        let enclosing = lineage.compactMapValues { path in path.inner.first { own[$0] == .collection } }
        let lists = operable.filter { own[$0.id] == .collection }.map { list in
            let columns = Set(list.values[.columns]?.elements ?? [])
            let members = list.members(in: held, paging: snapshot.page).filter { id in enclosing[id] == list.id && own[id] != .collection && held[id]?.role != .column && !columns.contains(id) }
            return (list: list, members: members)
        }
        let indexed: [ElementID: Int] = Dictionary(lists.flatMap { list, members in list.indices(of: members, in: held, paging: snapshot.page) }) { first, _ in first }
        let classes = own.merging(lists.flatMap(\.members).map { item in (item, held[item]?.position == nil ? own[item] ?? .row : .row) }) { _, row in row }
        let shownTabs = Set(operable.filter { $0.role == .tabGroup }.compactMap { $0.contentValue?.element })
        let separators = Set(operable.filter { member in member.role == .menuItem && member.flag(.enabled) == false && member.elementChildren.isEmpty && named(member) == nil }.map(\.id))
        let separated = Set(
            Set(separators.compactMap { separator in parents[separator] }).flatMap { menu in
                (held[menu]?.elementChildren ?? []).adjacentPairs().compactMap { before, after in separators.contains(before) ? after : nil }
            })
        let placements: [(element: ElementSnapshot<ElementID>, inner: [ElementID], parent: ElementID?, consumer: ElementID?)] = operable.map { member in
            let inner = lineage[member.id]?.inner ?? []
            let parent = inner.first { classes[$0] == .row || classes[$0] == .collection }
            let staticLabel = member.role == .staticText && own[member.id] == .label
            let consumer = inner.first { scope in
                classes[scope] == .measure || (classes[scope] == .choice && (held[scope]?.role == .popUpButton || held[scope]?.role == .comboBox)) || held[scope]?.role == .scrollBar
                    || (staticLabel && (classes[scope] == .action || classes[scope] == .toggle || classes[scope] == .item))
            }
            return (member, inner, parent, consumer)
        }
        let (independent, consumed) = placements.partitioned { $0.consumer != nil }
        let beneath = Dictionary(grouping: placements, by: \.parent).mapValues { $0.map(\.element) }
        let inside = Dictionary(grouping: consumed, by: \.consumer).mapValues { $0.map(\.element) }
        let classified: [(element: ElementSnapshot<ElementID>, inner: [ElementID], parent: ElementID?, kind: Control.Kind)] = independent.compactMap { placed in
            let owner = lineage[placed.element.id]?.owner.flatMap { kinds[$0] }
            return switch classes[placed.element.id] {
            case nil: nil
            case .label? where owner == .web: nil
            case let kind?: (placed.element, placed.inner, placed.parent, kind)
            }
        }
        let candidates: [ElementSnapshot<ElementID>] = classified.filter(\.element.statesSelection).map(\.element)
        let grouped: [ElementID: [ElementSnapshot<ElementID>]] = Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }
        let sets: [[ElementSnapshot<ElementID>]] = grouped.values.flatMap { siblings -> [[ElementSnapshot<ElementID>]] in
            let selectable: [ElementSnapshot<ElementID>] = siblings.filter { element in element.role == .radioButton || element.subrole == .segment }
            return selectable.chunked { first, next in first.role == next.role && first.subrole == next.subrole }.filter { run in run.count >= 2 }.map(Array.init)
        }
        let leaders = Dictionary(sets.compactMap { set in set.first.map { leader in (leader.id, set) } }) { first, _ in first }
        let followers = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries = classified.filter { entry in !followers.contains(entry.element.id) }.compactMap { element, inner, parent, kind in
            let stated = { (attribute: NSAccessibility.Attribute) in element.labelled(attribute).map { (label: $0, source: element.id) } }
            let caption = named(element).map { (label: $0, source: element.id) } ?? element.caption(in: held)
            let child: (label: Control.Label, source: ElementID)? =
                element.canDisclose ? inside[element.id]?.firstNonNil { inner in inner.labelled(.value).map { (label: $0, source: inner.id) } } : nil
            let label: (label: Control.Label, source: ElementID)? =
                switch kind {
                case .label: stated(.value) ?? caption
                case .row: element.rowLabel(over: element.canDisclose ? beneath[element.id] ?? [] : [], in: held)
                case .action, .toggle, .item: (caption ?? child) ?? (stated(.value) ?? stated(.roleDescription))
                case .choice, .collection, .number, .measure, .text, .color, .date, .region: caption ?? stated(element.role == .staticText ? .value : .roleDescription)
                }
            let set: [ElementSnapshot<ElementID>]? = leaders[element.id]
            return kind == .label && label == nil ? nil : (element: element, inner: inner, parent: parent, kind: set.map { _ in Control.Kind.choice } ?? kind, set: set, label: label)
        }
        let assigned = entries.compactMap { entry in lineage[entry.element.id]?.owner.flatMap { owner in scopes[owner].map { (entry: entry, owner: owner, container: $0.locator) } } }
        let addressed = OrderedDictionary(grouping: assigned, by: \.owner).flatMap { owner, members in
            let group = members.map(\.entry)
            let keyed = group.map { entry in
                entry.label.flatMap { label, _ in Locator.Step.Key.label(folding: label.text) }.map { key in Locator.Step(role: .element(entry.element.role ?? .unknown), key: key) }
            }
            let counts = Dictionary(keyed.compactMap { step in step.map { step in (step, 1) } }, uniquingKeysWith: +)
            let prior = retaining.flatMap { $0.container == scopes[owner]?.ref ? $0.controls : nil }
            let reserved = Set(prior?.values.compactMap { $0.locator.steps.last } ?? [])
            let pinned: [Int: Locator.Step] =
                prior.map { known in
                    Dictionary(
                        uniqueKeysWithValues: group.enumerated().compactMap { index, entry -> (Int, Locator.Step)? in
                            switch known[entry.element.id] {
                            case let held? where held.kind == entry.kind && held.role == entry.element.role && (held.label == entry.label?.label || held.locator.positional):
                                held.locator.steps.last.map { (index, $0) }
                            default: nil
                            }
                        })
                } ?? [:]
            let identities: [(role: NSAccessibility.Role, keys: [Locator.Step.Key])] = zip(group, keyed).map { entry, step in
                let section = step.flatMap { step in counts[step, default: 0] > 1 ? sections[entry.element.id] : nil }
                let label = section.flatMap { section in entry.label.map { label, _ in Control.Label(text: "\(section.name) \(label.text)", source: label.source) } } ?? entry.label?.label
                let identity = entry.element.identify(by: label, withholding: names)
                let position = prior != nil && entry.kind == .row ? entry.element.rowIndex(in: indexed) : nil
                return position.map { (identity.role, identity.keys + [.offset(from: nil, by: $0 + 1)]) } ?? identity
            }
            let distinct = Locator.Step.distinguish(identities, reserved: reserved, retaining: pinned)
            return zip(members, distinct).map { member, step in
                let locator = member.container.appending(step)
                return (owner: owner, entry: member.entry, locator: locator, ref: intern(locator))
            }
        }
        let refs = Dictionary(scopes.map { id, scope in (id, scope.ref) } + ancestorRefs.map { id, ref in (id, ref) } + addressed.map { address in (address.entry.element.id, address.ref) }) {
            first, _ in first
        }

        // --- [CONTROLS]

        let focus = { (element: ElementSnapshot<ElementID>) in element.flag(.focused) == true || snapshot.focused == element.id ? true : nil }
        let runs = snapshot.runs.filter { id, _ in held[id]?.canDisclose == true }.mapValues { lines in lines.map { $0.referring(to: refs, in: held) } }
        let built: [(owner: ElementID, control: Control, located: [(ref: Int, element: ElementID)])] = addressed.map { owner, entry, locator, ref in
            let element = entry.element
            let role = element.role ?? .unknown
            let content = element.canDisclose ? element : nil
            let related = { (attribute: NSAccessibility.Attribute) -> Int? in
                switch element.values[attribute]?.element {
                case let id? where id != element.id && lineage[id]?.owner == owner && enclosing[id] == enclosing[element.id]: refs[id]
                default: nil
                }
            }
            let characters = content?.values[.numberOfCharacters]?.index
            let (item, row, counted, total): (ElementSnapshot<ElementID>?, ElementSnapshot<ElementID>?, Int?, Int?) =
                switch entry.kind {
                case .item: (element, nil, nil, nil)
                case .row: (nil, element, nil, nil)
                case .text: (nil, nil, characters, nil)
                case .collection: (nil, nil, nil, content?.totalRows)
                case .action, .toggle, .choice, .number, .measure, .color, .date, .region, .label: (nil, nil, nil, nil)
                }
            let children = OrderedSet(element.elementChildren).compactMap { held[$0] }
            let components: [ElementSnapshot<ElementID>] = inside[element.id] ?? []
            let opened = children.firstIndex { child in child.role == .menu }.map { (index: Int) -> (ref: Int, element: ElementID) in
                let identities = children.map { child in child.identify(by: named(child), withholding: names) }
                return (ref: intern(locator.appending(Locator.Step.distinguish(identities)[index])), element: children[index].id)
            }
            let offered: [ElementSnapshot<ElementID>] =
                switch (entry.set, role) {
                case (let members?, _): members
                case (nil, .tabGroup): element.tabs(in: held)
                case (nil, .radioGroup): children
                case (nil, .popUpButton), (nil, .comboBox): components.filter { $0.elementChildren.isEmpty && $0.role != .button }
                case (nil, _): []
                }
            let listed = offered.map { option in (element: option, text: option.optionText(recognized: recognized[option.id])) }
            let optionSteps = Locator.Step.distinguish(
                listed.map { option in (role: option.element.role ?? .unknown, keys: option.text.flatMap { text in Locator.Step.Key.label(folding: text, withholding: names) }.map { [$0] } ?? []) })
            let choices = zip(listed, optionSteps).compactMap { option, step in
                option.text.map { text in (option: Control.Option(label: text, ref: intern(locator.appending(step)), help: option.element.text(.help)), element: option.element.id) }
            }
            let options = choices.map(\.option)
            let chosen =
                listed.first { option in option.element.statesSelection && (option.element.contentValue?.number == 1 || option.element.flag(.selected) == true) }
                ?? (role == .popUpButton ? element.contentValue?.string.flatMap { text in listed.first { option in option.text == text } } : nil)
            let scroll: Control.Scroll? = parents[element.id].flatMap { parent in held[parent]?.scroll(in: held) }
            let stated: AttributeValue<Int>? = element.visibleValue(scrollable: scroll?.verticalScrollBar != nil || scroll?.horizontalScrollBar != nil).flatMap { value in
                value.references.isEmpty ? value.compactMap { _ in nil } : nil
            }
            let value: AttributeValue<Int>? =
                switch (entry.kind, content) {
                case (_, nil): nil
                case (.choice, _): chosen?.text.map(AttributeValue<Int>.text(value:)) ?? stated
                case (.measure, _): stated ?? components.firstNonNil { member -> AttributeValue<Int>? in member.contentValue?.string.map(AttributeValue<Int>.text(value:)) }
                case _ where entry.kind.traits.holdsValueAttribute: stated
                default: nil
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
            let disclosable = beneath[element.id]?.contains { $0.role == .disclosureTriangle } == true
            let disclosed: Bool? = row?.flag(.disclosing).flatMap { open in open || disclosable ? open : nil }
            let frames: [CGRect] = (entry.set ?? [element]).compactMap { shown in
                let areas = ancestry(shown.id).dropFirst().compactMap { scope in held[scope] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
                return shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }
            }.filter(\.isFiniteNonEmpty)
            let labels = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != entry.label?.label.text }
            let path = chain([element.id], entry.inner)
            let section = path.prefix { $0 != entry.parent }.firstNonNil { sections[$0] }
            let presentation = Control.Presentation(
                label: entry.label?.label, labels: labels.nonEmpty, section: section?.name, help: entry.set == nil ? element.text(.help) : nil,
                frame: frames.reduce(CGRect?.none) { bound, frame in bound?.union(frame) ?? frame })
            let spoken: String? = content?.text(.valueDescription).flatMap { text in text.isEmpty || text == value?.text ? nil : text }
            let interaction = Control.Interaction(
                value: value, valueDescription: spoken, composing: content?.composing, enabled: element.flag(.enabled), focused: focus(element), selected: selected, options: options.nonEmpty,
                range: [Control.Kind.number, .measure].contains(entry.kind) ? content?.valueRange : nil, orientation: element.orientation, opens: opened?.ref,
                opensPopup: element.opensPopup ? true : nil, popup: element.text(.popupValue).flatMap(Control.Popup.init(rawValue:)), expanded: expandable ? element.flag(.expanded) ?? disclosed : nil,
                actions: actions.nonEmpty, alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil,
                invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)), required: element.flag(.required) == true ? true : nil,
                current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)))
            let table = enclosing[element.id] ?? entry.inner.first { held[$0]?.values[.columns]?.list != nil }
            let cell = path.prefix { $0 != table }.first { held[$0]?.role == .cell }.flatMap { held[$0] }
            let column = cell.flatMap { cell -> String? in
                let columns: ElementSnapshot<ElementID>.Field? = table.flatMap { held[$0]?.observations.first { $0.name == .columns } }
                let header: ElementID? =
                    switch (columns, cell.values[.columnIndexRange]?.characterRange) {
                    case (let field?, let range?) where !range.isEmpty && (0...range.lowerBound).contains(field.offset) && range.lowerBound < (field.count ?? NSNotFound):
                        field.observation.projected?.list?.dropFirst(range.lowerBound - field.offset).first?.element.flatMap { held[$0]?.values[.header]?.element }
                    default: nil
                    }
                let title = (header ?? cell.values[.header]?.element).flatMap { held[$0] }
                return title?.cellLabel(in: held)?.label.text ?? cell.text(.header)
            }
            let collection = Control.Collection(
                level: row?.values[.disclosureLevel]?.index, index: row?.rowIndex(in: indexed), parent: entry.parent.flatMap { refs[$0] }, disclosedBy: related(.disclosedByRow), total: total,
                sort: element.sort, column: column, scroll: scroll)
            let editable: ElementSnapshot<ElementID>? =
                switch entry.kind {
                case .text, .measure, .date: content
                case .choice where role == .comboBox: content
                default: nil
                }
            let selections: [AttributeValue<ElementID>] = editable?.values[.selectedTextRanges]?.list ?? editable?.values[.selectedTextRange].map { selection in [selection] } ?? []
            let bounded: [Range<Int>] = selections.compactMap(\.characterRange).filter { range in range.upperBound <= (characters ?? NSNotFound) }
            let ranges: [AccessibilityControl.TextRange] = bounded.map { range in AccessibilityControl.TextRange(range) }
            let text = Control.Text(
                placeholder: element.text(.placeholderValue), selectedTextRanges: ranges.nonEmpty, numberOfCharacters: counted,
                insertionPointLineNumber: editable?.values[.insertionPointLineNumber]?.index, runs: runs[element.id])
            let menu = Control.Menu(mark: mark, shortcut: item?.shortcut, separated: separated.contains(element.id) ? true : nil, alternate: related(.menuItemPrimaryUIElement))
            let sources = Control.Sources(
                direct: element.directLabel, label: entry.label?.source, section: section?.source, attachments: Set(snapshot.runs[element.id]?.compactMap(\.attachment) ?? []))
            let control = Control(
                ref: ref, locator: locator, kind: entry.kind, role: role, subrole: element.subrole, presentation: presentation, interaction: interaction, menu: menu, collection: collection,
                text: text, sources: sources)
            return (owner: owner, control: control, located: [(ref: ref, element: element.id)] + choices.map { (ref: $0.option.ref, element: $0.element) } + (opened.map { [$0] } ?? []))
        }

        // --- [CONTAINERS]

        let claimed = titles.union(consumed.map(\.element.id)).union(classified.map(\.element.id))
        let owned: [ElementID: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { controls in controls.map(\.control) }
        let broken = samples.lazy.filter { sample in
            sample.children(paging: snapshot.page).contains { child in lost.contains(child) || (routes[child] != sample.id && ancestry(sample.id).contains(child)) }
        }
        let truncated = snapshot.incomplete.union(broken.map(\.id)).union(Set(proposed.keys).subtracting(valid.keys))
        let rows: [CGWindowID: InstanceState.Window] = snapshot.windows.keyed(by: \.number)
        let members: [ElementID?: [ElementSnapshot<ElementID>]] = Dictionary(grouping: contents) { element in lineage[element.id]?.owner }
        let assembled: [Container] = scopes.values.map { element, kind, locator, ref in
            let inner: [ElementSnapshot<ElementID>] = members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isFiniteNonEmpty ? frame : nil }
            let anchor = anchors[element.id]
            let owning: CGWindowID? = owners(element.id).firstNonNil { scope in held[scope]?.window ?? anchors[scope]?.window }
            let window = snapshot.window(of: element, within: windowFrameTolerance) ?? owning
            let parent: Int? =
                switch lineage[element.id]?.owner.flatMap({ refs[$0] }) ?? anchor?.parent {
                case ref?: nil
                case let parent: parent
                }
            let row: InstanceState.Window? = window.flatMap { number in rows[number] }
            let modal: Bool = element.flag(.modal) == true || kind == .sheet
            let partial = truncated.contains(element.id) || inner.contains { truncated.contains($0.id) }
            let answers = Dictionary(omittingRepeatedKeysIn: inner.lazy.filter { $0.role == .button }.compactMap { button in button.text(.identifier).map { ($0, button.id) } })
            let button = { (attribute: NSAccessibility.Attribute) -> ElementID? in
                switch (element.observations.first { $0.name == attribute }?.observation, partial) {
                case (.value(.element(let id))?, _) where lineage[id]?.owner == element.id && kinds[id] == nil: id
                case (.refused(.noValue)?, false), (.refused(.attributeUnsupported)?, false), (nil, false): filePanelButtonIdentifiers[attribute].flatMap { answers[$0] }
                default: nil
                }
            }
            let close = button(.closeButton)
            let lines = inner.filter { member in member.role == .staticText && member.worded && !claimed.contains(member.id) }.compactMap { line in line.contentValue?.string.map { (line.id, $0) } }
            let buttons = [close, button(.minimizeButton), button(.zoomButton), button(.fullScreenButton)].compactMap(\.self).compactMap { refs[$0] }
            return Container(
                ref: ref, locator: locator, kind: kind, title: kind == .menu ? anchor?.title ?? named(element)?.text : named(element)?.text ?? anchor?.title, help: element.text(.help),
                document: element.document, edited: close.flatMap { held[$0]?.flag(.edited) }, fullScreen: element.flag(.fullScreen), minimized: element.flag(.minimized) ?? row?.minimized,
                loaded: element.flag(.loaded), loadingProgress: element.values[.loadingProgress]?.number, window: window, frame: frame, layer: row?.layer,
                closed: kind == .menu && (frame == nil || (!snapshot.windows.isEmpty && row?.onScreen != true)), modal: modal, prompting: modal && (kind.isPrompting || frame != nil),
                focused: focus(element), parent: parent, default: button(.defaultButton).flatMap { refs[$0] }, cancel: button(.cancelButton).flatMap { refs[$0] }, close: close.flatMap { refs[$0] },
                windowButtons: buttons.nonEmpty, text: lines.map(\.1), textSources: lines.map(\.0), runs: runs[element.id], truncated: partial, opaque: heads.contains(element.id) && kind != .menu,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary { init(omittingRepeatedKeysIn pairs: some Sequence<(Key, Value)>) { self = [Key: Value?](pairs.lazy.map { ($0.0, Optional($0.1)) }) { _, _ in nil }.compactMapValues(\.self) } }

extension Dictionary where Key == Value {
    fileprivate var rooted: Self {
        let children = [Key: [Self.Element]](grouping: self, by: \.value)
        let first = children.keys.filter { self[$0] == nil }.flatMap { children[$0] ?? [] }
        let levels = Swift.sequence(first: first) { level in level.flatMap { children[$0.key] ?? [] } }
        return Self(uniqueKeysWithValues: levels.lazy.prefix { !$0.isEmpty }.joined().map { ($0.key, $0.value) })
    }
}
