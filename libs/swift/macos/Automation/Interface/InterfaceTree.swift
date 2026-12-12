internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import KeyLayout
internal import OrderedCollections
internal import RegexBuilder
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct InterfaceTree: Encodable, Sendable {
    // --- [TYPES]

    @TaggedDecodable package enum ReadScope: Sendable {
        case application
        case container(ref: Int)
        case menu(ref: Int)
        case rows(ref: Int, from: Int, count: Int)
        case text(ref: Int)
        case menus
    }

    package struct CachedContainers: Decodable, Sendable {
        let build: String?
        let containers: Set<Locator>
        let labels: Set<String>
    }

    struct Pointer: Encodable, Sendable {
        let cursor: DesktopCursor.Shape?
        let draggingFrame: CGRect?
    }

    private struct Node: Encodable {
        enum Kind: String, Encodable { case container, control, option }

        let kind: Kind
        let held: any Encodable
        let children: [Self]

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: StringCodingKey.self)
            try fields.encode(kind, forKey: .tag)
            try held.encode(to: encoder)
            try fields.encode(children, forKey: "children")
        }
    }

    private enum CodingKeys: CodingKey { case sequence, elements, pointer }

    // --- [PROPERTIES]

    let sequence: Int
    let containers: [Container]
    let located: [Int: AccessibilityElement.ID]
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    var pointer: Pointer?

    // --- [OPERATIONS]

    package func encode(to encoder: any Encoder) throws {
        let (roots, nested) = Self.nest(containers, ref: \.ref, parent: \.parent)
        func container(_ held: Container) -> Node {
            let (top, cells) = Self.nest(held.controls, ref: \.ref, parent: \.parent)
            func control(_ held: Control, rows: ArraySlice<Control> = []) -> Node {
                let options: [Node] = (held.options ?? []).map { option in Node(kind: .option, held: option, children: []) }
                return Node(kind: .control, held: held, children: options + (cells[held.ref] ?? []).map { cell in control(cell) } + rows.map { row in control(row) })
            }
            let runs: [Node] = top.chunked { _, next in next.kind == .row }.flatMap { run in
                run[run.startIndex].kind == .collection ? [control(run[run.startIndex], rows: run.dropFirst())] : run.map { item in control(item) }
            }
            return Node(kind: .container, held: held, children: runs + (nested[held.ref] ?? []).map(container))
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(roots.map(container), forKey: .elements)
        try fields.encodeIfPresent(pointer, forKey: .pointer)
    }

    private static func nest<Item>(_ items: [Item], ref: KeyPath<Item, Int>, parent: KeyPath<Item, Int?>) -> (top: [Item], inner: [Int: [Item]]) {
        let refs = Set(items.map { item in item[keyPath: ref] })
        let (top, inner) = items.partitioned { item in item[keyPath: parent].map { parent in parent != item[keyPath: ref] && refs.contains(parent) } == true }
        return (top, Dictionary(grouping: inner) { item in item[keyPath: parent] ?? item[keyPath: ref] })
    }
}

// --- [INITIALIZATION] ------------------------------------------------------------------

extension InterfaceTree {
    init(_ snapshot: AccessibilitySnapshot, sequence: Int, under: [AccessibilityElement.ID: Locator] = [:], locale: Locale = .autoupdatingCurrent, ref intern: (Locator) -> Int) {
        let read: [AccessibilityElement.ID: AccessibilityElement] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        let (_, opaque, uncovered) = snapshot.coverage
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
            let host: AccessibilityElement? = opaque[row.number].flatMap { id in read[id] }
            let head: AccessibilityElement =
                host.map { host in
                    AccessibilityElement(
                        id: host.id, values: host.values.merging([.children: listing]) { _, drawn in drawn }, actions: host.actions, window: host.window, descriptions: host.descriptions,
                        settable: host.settable, rows: host.rows)
                }
                ?? AccessibilityElement(
                    id: slot(row.number, 0),
                    values: placed(row.frame, [.role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue), .title: row.title.map(AttributeValue.text(value:)), .children: listing]),
                    window: row.number)
            return (head, members, host != nil)
        }
        let held: [AccessibilityElement.ID: AccessibilityElement] = read.merging(regions.flatMap { region in [region.head] + region.members.map(\.element) }.map { element in (element.id, element) }) {
            _, drawn in drawn
        }
        let synthesized = Set(regions.flatMap { region in (region.hosted ? [] : [region.head.id]) + region.members.map(\.element.id) })
        let heads = Set(regions.map(\.head.id))
        let roots = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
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
        let identify = { (element: AccessibilityElement, label: Control.Label?) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) in
            let keys: [Locator.Step.Key?] = [
                element.text(.identifier).map(Locator.Step.Key.identifier(value:)), element.text(.domIdentifier).map(Locator.Step.Key.identifier(value:)),
                element.text(.document).flatMap(URL.init(string:)).map(Locator.Step.Key.document(at:)), label.flatMap { label in Locator.Step.Key.label(folding: label.text, withholding: withheld) }
            ]
            return (element.role ?? .unknown, keys.compactMap(\.self))
        }
        let traversed: [(id: AccessibilityElement.ID, via: AccessibilityElement.ID?)] = Swift.sequence(
            state: (pending: roots.reversed().map { root in (id: root, via: AccessibilityElement.ID?.none) }, seen: Set<AccessibilityElement.ID>())
        ) { state -> (id: AccessibilityElement.ID, via: AccessibilityElement.ID?)?? in
            state.pending.popLast().map { next in
                let fresh = state.seen.insert(next.id).inserted
                let children: [AccessibilityElement.ID] = fresh ? held[next.id]?.children(paging: snapshot.page) ?? [] : []
                state.pending.append(
                    contentsOf: children.reversed().filter { child in held[child] != nil && !state.seen.contains(child) && !roots.contains(child) }.map { child in (id: child, via: next.id) })
                return fresh ? next : nil
            }
        }.compactMap(\.self)
        let parents: [AccessibilityElement.ID: AccessibilityElement.ID] = held.compactMapValues { element in element.values[.parent]?.element.flatMap { parent in held[parent]?.id } }.merging(
            traversed.compactMap { entry in entry.via.map { via in (entry.id, via) } }
        ) { stated, _ in stated }
        let ancestry = { (id: AccessibilityElement.ID) in Swift.sequence(first: id) { child in parents[child] }.prefix(held.count) }
        let kinds: [AccessibilityElement.ID: Container.Kind] = held.compactMapValues { element in element.containerKind(root: roots.contains(element.id), in: snapshot) }
        let lineage: [AccessibilityElement.ID: (owner: AccessibilityElement.ID?, inner: [AccessibilityElement.ID])] = held.mapValues { element in
            let chain = ancestry(element.id).dropFirst()
            let owner: AccessibilityElement.ID? = chain.first { scope in kinds[scope] != nil }
            return (owner, chain.prefix { scope in scope != owner })
        }
        let owners = { (id: AccessibilityElement.ID) in Swift.sequence(first: id) { scope in lineage[scope]?.owner }.prefix(held.count) }
        let scoped: [(element: AccessibilityElement, kind: Container.Kind)] = traversed.compactMap { entry in held[entry.id].flatMap { element in kinds[entry.id].map { kind in (element, kind) } } }
        let families: [AccessibilityElement.ID?: [AccessibilityElement]] = Dictionary(grouping: scoped.map(\.element)) { (element: AccessibilityElement) -> AccessibilityElement.ID? in
            lineage[element.id]?.owner
        }
        let steps: [AccessibilityElement.ID: Locator.Step] = Dictionary(
            uniqueKeysWithValues: families.values.flatMap { (siblings: [AccessibilityElement]) -> Zip2Sequence<[AccessibilityElement.ID], [Locator.Step]> in
                let identities: [(role: NSAccessibility.Role, keys: [Locator.Step.Key])] = siblings.map { (element: AccessibilityElement) in identify(element, named(element)) }
                return zip(siblings.map(\.id), Locator.Step.distinguish(identities))
            })
        let scopes: OrderedDictionary<AccessibilityElement.ID, (element: AccessibilityElement, kind: Container.Kind, locator: Locator, ref: Int)> = OrderedDictionary(
            uniqueKeysWithValues: scoped.map { element, kind in
                let chain: [AccessibilityElement.ID] = owners(element.id).reversed()
                let root: Locator? = chain.first.flatMap { root in under[root] }
                let locator = Locator(steps: (root?.steps ?? []) + chain.dropFirst(root == nil ? 0 : 1).compactMap { scope in steps[scope] })
                return (element.id, (element: element, kind: kind, locator: locator, ref: intern(locator)))
            })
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
        let marked = Set(operable.filter { member in member.text(.value) != nil }.map(\.id)).subtracting(measured)
        let sections: [AccessibilityElement.ID: String] = Dictionary(
            snapshot.elements.flatMap { element in element.values[.sections]?.list ?? [] }.compactMap { section in
                section.record.flatMap { fields in
                    fields[AccessibilitySectionKey.object]?.element.flatMap { object in fields[AccessibilitySectionKey.description]?.text.flatMap { text in text.isEmpty ? nil : (object, text) } }
                }
            }
        ) { first, _ in first }
        let own: [AccessibilityElement.ID: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in member.controlKind(measured: measured.contains(member.id), recognized: recognized[member.id]).map { kind in (member.id, kind) } })
        let lists: [AccessibilityElement.ID: [AccessibilityElement.ID]] = Dictionary(
            uniqueKeysWithValues: operable.filter { member in own[member.id] == .collection }.map { list in (list.id, list.members(in: held, paging: snapshot.page)) })
        let indexed: [AccessibilityElement.ID: Int] = Dictionary(
            lists.flatMap { list, members -> [(AccessibilityElement.ID, Int)] in
                let listed = members.compactMap { member in held[member] }
                let keyed = listed.compactMap { member in (member.position ?? held[list]?.children.firstIndex(of: member.id)).map { place in (member.id, place) } }
                return listed.contains { member in member.position == nil } && keyed.count < listed.count ? [] : keyed
            }
        ) { first, _ in first }
        let classes = own.merging(lists.values.joined().map { item in (item, held[item]?.position == nil ? own[item] ?? .row : .row) }) { _, row in row }
        let selecting = { (element: AccessibilityElement) in element.role == .radioButton || element.subrole == .segment || element.subrole == .tabButtonSubrole }
        let optionText = { (element: AccessibilityElement) in named(element)?.text ?? element.text(.value) }
        let caption = { (element: AccessibilityElement) in
            element.values[.titleUIElement]?.element.flatMap { title in held[title] }.flatMap { title in title.label(recognized: nil) ?? title.labelled(.value) }
        }
        let shownTabs = Set(operable.filter { member in member.role == .tabGroup }.compactMap { group in group.values[.value]?.element })
        let separators = Set(operable.filter { member in member.role == .menuItem && member.flag(.enabled) == false && member.elementChildren.isEmpty && named(member) == nil }.map(\.id))
        let separated = Set(
            Set(separators.compactMap { separator in parents[separator] }).flatMap { menu in
                (held[menu]?.elementChildren ?? []).adjacentPairs().compactMap { before, after in separators.contains(before) ? after : nil }
            })
        let placements: [(element: AccessibilityElement, inner: [AccessibilityElement.ID], parent: AccessibilityElement.ID?, consumer: AccessibilityElement.ID?)] = operable.map { member in
            let inner = lineage[member.id]?.inner ?? []
            let parent = classes[member.id] == .row && inner.first.flatMap { scope in classes[scope] } == .collection ? inner.first : inner.first { scope in classes[scope] == .row }
            let consumer = inner.first { scope in classes[scope] == .measure || classes[scope] == .choice && (held[scope]?.role == .popUpButton || held[scope]?.role == .comboBox) }
            return (member, inner, parent, consumer)
        }
        let beneath = Dictionary(grouping: placements, by: \.parent)
        let inside = Dictionary(grouping: placements, by: \.consumer)
        let classified = placements.compactMap { placed in
            placed.consumer == nil ? classes[placed.element.id].map { kind in (element: placed.element, inner: placed.inner, parent: placed.parent, kind: kind) } : nil
        }
        let candidates = classified.filter { entry in selecting(entry.element) || entry.kind == .action && entry.element.role == .button }.map(\.element)
        let sets: [[AccessibilityElement]] = Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }.values.flatMap { siblings in
            let buttons = siblings.filter { element in element.role == .button && element.actions.contains(.press) }
            let radios = siblings.filter { element in element.role == .radioButton || element.subrole == .segment }.chunked { first, next in first.role == next.role && first.subrole == next.subrole }
            return radios.filter { run in run.count >= 2 }.map(Array.init) + (buttons.count >= 2 && buttons.count == siblings.count ? [buttons] : [])
        }
        let leaders = Dictionary(sets.compactMap { set in set.first.map { leader in (leader.id, set) } }) { first, _ in first }
        let followers = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries = classified.filter { entry in !followers.contains(entry.element.id) }.map { element, inner, parent, kind in
            let fallback: [NSAccessibility.Attribute] =
                switch (kind, element.role) {
                case (.action, _), (.toggle, _), (.item, _): [.value, .roleDescription]
                case (_, .staticText): [.value]
                case (_, _): [.roleDescription]
                }
            let label: Control.Label? =
                switch kind {
                case .label: nil
                case .row:
                    element.label(recognized: nil) ?? (beneath[element.id] ?? []).firstNonNil { cell in cell.element.label(recognized: nil) ?? caption(cell.element) ?? cell.element.labelled(.value) }
                case .action, .toggle, .choice, .collection, .number, .measure, .text, .color, .date, .item, .region: named(element) ?? caption(element) ?? fallback.firstNonNil(element.labelled)
                }
            return (element: element, inner: inner, parent: parent, kind: leaders[element.id] == nil ? kind : .choice, set: leaders[element.id], label: label)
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
                    return identify(entry.element, section.flatMap { section in entry.label.map { label in Control.Label(text: "\(section) \(label.text)", source: label.source) } } ?? entry.label)
                })
            return zip(group, distinct.map(container.appending)).map { entry, locator in (owner: owner, entry: entry, locator: locator, ref: intern(locator)) }
        }
        let refs = Dictionary(scopes.map { id, scope in (id, scope.ref) } + addressed.map { address in (address.entry.element.id, address.ref) }) { first, _ in first }
        let shortcutKeys = Key.Special.allCases.filter { special in special.codes.glyph != nil && special != .capsLock }
        let built: [(owner: AccessibilityElement.ID, control: Control, located: [(ref: Int, element: AccessibilityElement.ID)])] = addressed.map { owner, entry, locator, ref in
            let element = entry.element
            let role = element.role ?? .unknown
            let (item, row): (AccessibilityElement?, AccessibilityElement?) = (entry.kind == .item ? element : nil, entry.kind == .row ? element : nil)
            let children = element.elementChildren.compactMap { child in held[child] }
            let opened = children.firstIndex { child in child.role == .menu }.map { index in
                (ref: intern(locator.appending(Locator.Step.distinguish(children.map { child in identify(child, named(child)) })[index])), element: children[index].id)
            }
            let offered: [AccessibilityElement] =
                switch (entry.set, role) {
                case (let members?, _): members
                case (nil, .tabGroup): ((element.values[.tabs]?.elements ?? []).compactMap { tab in held[tab] } + children.filter(selecting)).uniqued(on: \.id)
                case (nil, .radioGroup): children
                case (nil, .popUpButton), (nil, .comboBox):
                    (inside[element.id] ?? []).map(\.element).filter { option in option.elementChildren.isEmpty && option.role != .button && optionText(option) != nil }
                case (nil, _): []
                }
            let listed = offered.map { option in (element: option, text: optionText(option)) }
            let optionRefs = Locator.Step.distinguish(
                listed.map { option in
                    (role: option.element.role ?? .unknown, keys: option.text.flatMap { text in Locator.Step.Key.label(folding: text, withholding: withheld) }.map { key in [key] } ?? [])
                }
            ).map { step in intern(locator.appending(step)) }
            let options = zip(listed, optionRefs).compactMap { option, ref in option.text.map { text in Control.Option(label: text, ref: ref, help: option.element.text(.help)) } }
            let chosen =
                listed.first { option in selecting(option.element) ? option.element.values[.value]?.number == 1 || option.element.flag(.selected) == true : marked.contains(option.element.id) }
                ?? (role == .popUpButton ? element.text(.value).flatMap { text in listed.first { option in option.text == text } } : nil)
            let stated = element.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            let value: AttributeValue? =
                switch (entry.kind, element.subrole) {
                case (_, .secureTextField): nil
                case (.toggle, _): stated ?? .bool(value: false)
                case (.choice, _): chosen?.text.map(AttributeValue.text(value:)) ?? stated
                case (.measure, _): stated ?? (inside[element.id] ?? []).firstNonNil { unit in unit.element.text(.value) }.map(AttributeValue.text(value:))
                case (let kind, _): kind.traits.holdsValueAttribute ? stated : nil
                }
            let mark = item?.text(.menuItemMarkChar)
            let selected: Control.Evidence? =
                switch (entry.kind, role, element.flag(.selected)) {
                case (.item, .menuItem, _): mark.map { _ in .marked }
                case (_, _, true?): .attribute
                case (.row, _, _), (_, _, false?): nil
                case (_, _, nil): shownTabs.contains(element.id) ? .marked : nil
                }
            let opensMenu = opened != nil || element.opensPopup || role == .comboBox
            let unstated = entry.kind.traits.defaultActions.union([NSAccessibility.Action.raise, .scrollToVisibleAction] + (opensMenu ? [] : [.showMenu]))
            let actions = element.actions.filter { action in !unstated.contains(action) }.map { action in element.descriptions[action] ?? action.rawValue }
            let expandable = opensMenu || element.values[.linkedUIElements]?.elements.isEmpty == false || row != nil || role == .disclosureTriangle
            let disclosable = beneath[element.id]?.contains { cell in cell.element.role == .disclosureTriangle } == true
            let frames = (entry.set ?? [element]).compactMap { shown in
                let areas = ancestry(shown.id).dropFirst().compactMap { scope in held[scope] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
                return shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }.flatMap { visible in visible.isEmpty ? nil : visible }
            }
            let labels = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != entry.label?.text }
            let range = Control.Range(
                minimum: element.values[.minValue]?.number, maximum: element.values[.maxValue]?.number, step: element.values[.valueIncrement]?.number, wraps: element.flag(.valueWraps))
            let presentation = Control.Presentation(
                label: entry.label, labels: labels.isEmpty ? nil : labels, section: ancestry(element.id).prefix { scope in scope != entry.parent }.firstNonNil { scope in sections[scope] },
                help: entry.set == nil ? element.text(.help) : nil, frame: frames.reduce(CGRect?.none) { bound, frame in bound?.union(frame) ?? frame })
            let interaction = Control.Interaction(
                value: value, enabled: element.flag(.enabled), focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil, selected: selected,
                options: options.isEmpty ? nil : options, range: range == Control.Range(minimum: nil, maximum: nil, step: nil, wraps: nil) ? nil : range, opens: opened?.ref,
                opensPopup: element.opensPopup ? true : nil, popup: element.text(.popupValue).flatMap(Control.Popup.init(rawValue:)),
                expanded: expandable ? element.flag(.expanded) ?? row?.flag(.disclosing).flatMap { open in open || disclosable ? open : nil } : nil, actions: actions.isEmpty ? nil : actions,
                alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil, invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)),
                required: element.flag(.required), current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)))
            let column = ([element] + entry.inner.compactMap { scope in held[scope] }).filter { scope in scope.role == .cell }.firstNonNil { cell -> String? in
                let table = ancestry(cell.id).dropFirst().firstNonNil { scope in held[scope]?.values[.columns]?.elements }
                let header: AccessibilityElement? =
                    switch (table, cell.values[.columnIndexRange]?.range) {
                    case let (columns?, range?) where columns.indices.contains(range.location): held[columns[range.location]]?.values[.header]?.element.flatMap { header in held[header] }
                    case (_, _): nil
                    }
                return header.flatMap(named)?.text ?? cell.text(.header)
            }
            let area = parents[element.id].flatMap { parent in held[parent] }.flatMap { area in area.role == .scrollArea ? area : nil }
            let offset = { (bar: NSAccessibility.Attribute, axis: KeyPath<CGSize, CGFloat>) -> Double? in
                switch (area?.values[.contentSize]?.size, area?.frame?.size) {
                case let (content?, shown?) where content[keyPath: axis] <= shown[keyPath: axis]: nil
                case (_, _): area?.values[bar]?.element.flatMap { id in held[id]?.values[.value]?.number }
                }
            }
            let sort: Control.Sort? =
                switch element.text(.sortDirection).map(NSAccessibility.SortDirectionValue.init(rawValue:)) {
                case .some(.ascending): .ascending
                case .some(.descending): .descending
                case .some, .none: nil
                }
            let collection = Control.Collection(
                level: row?.values[.disclosureLevel]?.integer, index: row.flatMap { row in row.values[.index]?.integer ?? indexed[row.id] }, parent: entry.parent.flatMap { parent in refs[parent] },
                disclosedBy: element.values[.disclosedByRow]?.element.flatMap { disclosing in refs[disclosing] }, total: entry.kind == .collection ? element.rows ?? lists[element.id]?.count : nil,
                sort: sort, column: column,
                scroll: area.map { area in
                    Control.Scroll(contentSize: area.values[.contentSize]?.size, horizontalScrollBar: offset(.horizontalScrollBar, \.width), verticalScrollBar: offset(.verticalScrollBar, \.height))
                })
            let characters = element.values[.numberOfCharacters]?.integer
            let ranges = (element.values[.selectedTextRanges]?.list ?? element.values[.selectedTextRange].map { range in [range] } ?? []).compactMap(\.range).compactMap {
                range -> Control.TextRange? in
                let (location, limit) = (max(0, range.location), characters ?? .max)
                return location <= limit ? Control.TextRange(location: location, length: min(max(0, range.length), limit - location)) : nil
            }
            let text = Control.Text(
                placeholder: element.text(.placeholderValue), selectedTextRanges: ranges.isEmpty ? nil : ranges, numberOfCharacters: entry.kind == .text ? characters : nil,
                insertionPointLineNumber: element.values[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line },
                runs: element.subrole == .secureTextField ? nil : snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) })
            let shortcut: Control.Shortcut? = item.flatMap { item in
                let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: item.values[.menuItemCmdModifiers]?.integer ?? 0))
                let modifiers: [(Modifier, Bool)] = [
                    (.command, !mask.contains(.noCommand)), (.shift, mask.contains(.shift)), (.option, mask.contains(.option)), (.control, mask.contains(.control)),
                    (.function, mask.contains(.function))
                ]
                let typed: Key? = item.text(.menuItemCmdChar).flatMap { text in text.count == 1 ? text.first : nil }.map(Key.init(_:))
                let key: Key? =
                    typed
                    ?? item.values[.menuItemCmdVirtualKey]?.integer.map { code -> Key in
                        let glyph = item.values[.menuItemCmdGlyph]?.integer.flatMap { glyph in Key.Special.glyphs[glyph] }.flatMap { special in shortcutKeys.contains(special) ? special : nil }
                        return (glyph ?? shortcutKeys.first { special in special.codes.key == CGKeyCode(clamping: code) }).map(Key.special) ?? .code(CGKeyCode(clamping: code))
                    }
                return key.map { key in Control.Shortcut(key: key, modifiers: modifiers.compactMap { modifier, pressed in pressed ? modifier : nil }) }
            }
            let menu = Control.Menu(
                mark: mark, shortcut: shortcut, separated: separated.contains(element.id) ? true : nil,
                alternate: element.values[.menuItemPrimaryUIElement]?.element.flatMap { primary in primary == element.id ? nil : refs[primary] })
            let control = Control(
                ref: ref, locator: locator, kind: entry.kind, role: role, subrole: element.subrole, presentation: presentation, interaction: interaction, menu: menu, collection: collection, text: text
            )
            return (
                owner: owner, control: control,
                located: [(ref: ref, element: element.id)] + zip(optionRefs, listed).map { ref, option in (ref: ref, element: option.element.id) } + (opened.map { opened in [opened] } ?? [])
            )
        }
        let claimed = titles.union(placements.filter { placed in placed.consumer != nil || classes[placed.element.id] != nil }.map(\.element.id))
        let owned: [AccessibilityElement.ID: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { controls in controls.map(\.control) }
        let truncated = Set(snapshot.truncated)
        let rows: [CGWindowID: InstanceState.Window] = snapshot.windows.keyed(by: \.number)
        let members: [AccessibilityElement.ID?: [AccessibilityElement]] = Dictionary(grouping: contents) { element in lineage[element.id]?.owner }
        let popUpLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        let assembled: [Container] = scopes.values.map { element, kind, locator, ref in
            let inner: [AccessibilityElement] = members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let enclosing: InstanceState.Window? = frame.flatMap { rect in
                snapshot.windows.filter { row in row.onScreen && row.layer >= popUpLevel && abs(row.frame.width - rect.width) <= 2 && abs(row.frame.height - rect.height) <= 2 }.min { first, second in
                    first.frame.width * first.frame.height < second.frame.width * second.frame.height
                }
            }
            let owning: CGWindowID? = owners(element.id).firstNonNil { scope in held[scope]?.window }
            let window: CGWindowID? = kind == .menu ? enclosing?.number ?? owning : owning ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in rows[number] }
            let modal: Bool = element.flag(.modal) == true
            let button = { (attribute: NSAccessibility.Attribute) -> Int? in element.values[attribute]?.element.flatMap { id in refs[id] } }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap(button)
            return Container(
                ref: ref, locator: locator, kind: kind, title: named(element)?.text, help: element.text(.help), document: element.text(.document).flatMap(URL.init(string:)),
                edited: element.values[.closeButton]?.element.flatMap { close in held[close]?.flag(.edited) }, fullScreen: element.flag(.fullScreen),
                minimized: element.flag(.minimized) ?? row?.minimized, loaded: element.flag(.loaded), loadingProgress: element.values[.loadingProgress]?.number, window: window, frame: frame,
                layer: row?.layer, closed: kind == .menu && frame == nil, modal: modal, prompting: modal && (kind == .sheet || kind == .prompt || frame != nil),
                focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil, parent: lineage[element.id]?.owner.flatMap { owner in refs[owner] },
                default: button(.defaultButton), cancel: button(.cancelButton), close: button(.closeButton), windowButtons: buttons.isEmpty ? nil : buttons,
                text: inner.filter { member in member.role == .staticText && member.worded && !claimed.contains(member.id) }.compactMap { member in member.text(.value) },
                runs: snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) },
                truncated: truncated.contains(element.id) || inner.contains { member in truncated.contains(member.id) }, opaque: heads.contains(element.id) && kind != .menu,
                controls: owned[element.id] ?? [])
        }
        let (addressable, drawn) = (scopes.map { id, scope in (ref: scope.ref, element: id) } + built.flatMap(\.located)).partitioned { entry in synthesized.contains(entry.element) }
        self.init(
            sequence: sequence, containers: assembled, located: Dictionary(addressable.map { entry in (entry.ref, entry.element) }) { first, _ in first },
            drawn: Dictionary(
                drawn.compactMap { entry -> (Int, (window: CGWindowID, frame: CGRect))? in
                    switch (held[entry.element]?.window, held[entry.element]?.frame) {
                    case let (window?, frame?): (entry.ref, (window, frame))
                    case (nil, _), (_, nil): nil
                    }
                }
            ) { first, _ in first })
    }
}
