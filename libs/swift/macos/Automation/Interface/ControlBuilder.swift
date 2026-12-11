internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import RegexBuilder
internal import Synchronization
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct ControlBuilder {
    // --- [TYPES]

    struct Built: Sendable {
        let refs: [Int: Int]
        let titles: Set<Int>
        let taken: Set<Int>
        let byOwner: [Int: [Control]]
        let located: [(ref: Int, element: Int)]
    }

    private struct Entry {
        let element: AccessibilityElement
        let kind: Control.Kind
        let set: [AccessibilityElement]?
        let label: Control.Label?
    }

    private struct Address {
        let owner: Int
        let entry: Entry
        let locator: Locator
        let ref: Int
    }

    private struct Topology {
        let titles: Set<Int>
        let taken: Set<Int>
        let sections: [Int: String]
        let lists: [Int: [Int]]
        let indexed: [Int: Int]
        let marked: Set<Int>
        let tabs: [Int: Int]
        let columned: [Int: String]
        let inside: [Int: [AccessibilityElement]]
        let beneath: [Int: [AccessibilityElement]]
        let parentOf: [Int: Int]
        let separated: Set<Int>
        let entries: [Entry]
    }

    // --- [PROPERTIES]

    private static let unitRegexCache: Mutex<[String: Regex<Substring>]> = Mutex([:])

    let snapshot: AccessibilitySnapshot
    let held: [Int: AccessibilityElement]
    let hierarchy: InterfaceHierarchy
    let recognizedLabels: [Int: RecognizedText]
    let locale: Locale

    // --- [DISCOVERY]

    private func discover() -> Topology {
        let parents = hierarchy.parents
        let titles = Set(snapshot.elements.compactMap { element in element.values[.titleUIElement]?.element.flatMap { title in title == parents[element.id] ? nil : title } })
        let operable = hierarchy.contents.filter { member in !titles.contains(member.id) }
        let unit: Regex<Substring> = Self.unitRegexCache.withLock { cache in
            let identifier = locale.identifier
            if let existing = cache[identifier] { return existing }
            let pattern = Regex {
                ZeroOrMore(.whitespace)
                FloatingPointFormatStyle<Double>(locale: locale)
                ZeroOrMore(.whitespace)
                CharacterClass(.digit, .whitespace, .anyOf(".,+-")).inverted
            }
            cache[identifier] = pattern
            return pattern
        }
        let measured = Set(snapshot.elements.compactMap { element in element.text(.value)?.prefixMatch(of: unit).map { _ in element.id } })
        let sectionObjectKey = AccessibilitySectionKey.object
        let sectionDescriptionKey = AccessibilitySectionKey.description
        let rawSections: [AttributeValue] = held.values.flatMap { element in element.values[.sections]?.list ?? [] }
        let sectionPairs: [(Int, String)] = rawSections.compactMap { section -> (Int, String)? in
            guard let fields = section.record,
                let object = fields[sectionObjectKey]?.element,
                let description = fields[sectionDescriptionKey]?.text,
                !description.isEmpty
            else { return nil }
            return (object, description)
        }
        let sections = Dictionary(sectionPairs) { first, _ in first }
        let own: [Int: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in
                Control.Kind(member, measured: measured.contains(member.id), recognized: recognizedLabels[member.id]).map { kind in (member.id, kind) }
            }
        )
        let lists: [Int: [Int]] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in own[member.id] == .collection ? (member.id, member.members(in: held, paging: snapshot.page)) : nil }
        )
        let indexed: [Int: Int] = Dictionary(lists.flatMap { list, members in held[list]?.indices(of: members, in: held) ?? [] }) { first, _ in first }
        let rowKinds: [(Int, Control.Kind)] = lists.values.joined().map { item in (item, held[item]?.position == nil ? own[item] ?? .row : .row) }
        let classes = own.merging(rowKinds) { _, row in row }
        let marked = Set(operable.filter { member in member.text(.value) != nil && !measured.contains(member.id) }.map(\.id))
        let tabs = Dictionary(operable.flatMap { member in (member.role == .tabGroup ? member.tabs(in: held) : []).map { tab in (tab.id, member.id) } }) { first, _ in first }
        let columnElements: [AccessibilityElement] = operable.filter { member in member.role == .column }
        let columns: [Int: [AccessibilityElement]] = Dictionary(grouping: columnElements) { column in parents[column.id] ?? column.id }
        let headers: [Int: [Int: String]] = columns.mapValues { columns in
            Dictionary(
                columns.compactMap { column -> (Int, String)? in
                    guard let id = column.values[.header]?.element,
                        let title = held[id]?.label(recognized: recognizedLabels[id])?.text,
                        !title.isEmpty
                    else { return nil }
                    return (column.id, title)
                }
            ) { first, _ in first }
        }
        let headed: [Int: String] = Dictionary(
            operable.compactMap { member in
                member.role == .cell ? (parents[member.id].flatMap { table in headers[table]?[member.id] } ?? member.text(.header)).map { header in (member.id, header) } : nil
            }
        ) { first, _ in first }
        let placements: [(element: AccessibilityElement, parent: Int?, consumer: Int?, column: String?)] = operable.map { member in
            let inner = hierarchy.lineage[member.id]?.inner ?? []
            let parent = zip([member.id] + inner, inner).lazy.compactMap { below, scope -> Int? in
                switch classes[scope] {
                    case .collection where classes[below] == .row && !inner.dropFirst().contains(scope): scope
                    case .row: scope
                    default: nil
                }
            }.first
            let consumer = inner.first { scope in
                let role = held[scope]?.role
                return (classes[scope] == .choice && (role == .popUpButton || role == .comboBox)) || classes[scope] == .measure
            }
            return (member, parent, consumer, ([member.id] + inner).lazy.compactMap { scope in headed[scope] }.first)
        }
        let columned = Dictionary(uniqueKeysWithValues: placements.compactMap { entry in entry.column.map { column in (entry.element.id, column) } })
        let enclosed = placements.compactMap { entry in entry.consumer.map { consumer in (element: entry.element, consumer: consumer) } }
        let inside = Dictionary(grouping: enclosed, by: \.consumer).mapValues { pairs in pairs.map(\.element) }
        let parented = placements.compactMap { entry in entry.parent.map { parent in (element: entry.element, parent: parent) } }
        let beneath = Dictionary(grouping: parented, by: \.parent).mapValues { pairs in pairs.map(\.element) }
        let parentOf = Dictionary(uniqueKeysWithValues: parented.map { entry in (entry.element.id, entry.parent) })
        let consumed = Set(enclosed.map(\.element.id))
        let classified = operable.compactMap { member in consumed.contains(member.id) ? nil : classes[member.id].map { kind in (element: member, kind: kind) } }
        let taken = consumed.union(classified.map(\.element.id))
        let candidates = classified.filter { entry in entry.element.statesSelection || entry.kind == .action && entry.element.role == .button }.map(\.element)
        let sets: [[AccessibilityElement]] = Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }.values.flatMap { siblings in
            let candidates = siblings.filter { element in element.role == .radioButton || element.subrole == .segment }
            let radios: [[AccessibilityElement]] = sequence(state: candidates[...]) { slice -> ArraySlice<AccessibilityElement>? in
                guard let first = slice.first else { return nil }
                let run = slice.prefix { element in element.role == first.role && element.subrole == first.subrole }
                slice = slice.dropFirst(run.count)
                return run
            }.filter { group in group.count >= 2 }.map(Array.init)
            let buttons = siblings.filter { element in element.role == .button && element.actions.contains(.press) }
            return radios + (buttons.count >= 2 && buttons.count == siblings.count ? [buttons] : [])
        }
        let leaders = Dictionary(uniqueKeysWithValues: sets.compactMap { set in set.first.map { leader in (leader.id, set) } })
        let followers = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries: [Entry] = classified.compactMap { element, kind in
            guard !followers.contains(element.id) else { return nil }
            let fallback: [NSAccessibility.Attribute] =
                switch (kind, element.role) {
                    case (.action, _), (.toggle, _), (.item, _): [.value, .roleDescription]
                    case (_, .staticText): [.value]
                    default: [.roleDescription]
                }
            let label: Control.Label? =
                switch kind {
                    case .label: nil
                    case .row: element.rowLabel(over: beneath[element.id] ?? [], in: held)
                    default:
                        {
                            let direct: Control.Label? = element.label(recognized: recognizedLabels[element.id]) ?? element.caption(in: held)
                            return direct ?? fallback.lazy.compactMap(element.labelled).first
                        }()
                }
            let set = leaders[element.id]
            return Entry(element: element, kind: set != nil ? .choice : kind, set: set, label: label)
        }
        let separatorIDs: [Int] = operable.compactMap { member -> Int? in
            let isMenuItem = member.role == .menuItem
            let isDisabled = member.flag(.enabled) == false
            let hasNoLabel = member.label(recognized: recognizedLabels[member.id]) == nil
            guard isMenuItem, isDisabled, hasNoLabel, member.elementChildren.isEmpty else { return nil }
            return member.id
        }
        let separators = Set(separatorIDs)
        let separatorParents = Set(separators.compactMap { separator in parents[separator] })
        let siblingGroups: [[Int]] = separatorParents.compactMap { parent in held[parent]?.elementChildren }
        let separatedIDs: [Int] = siblingGroups.flatMap { siblings -> [Int] in
            zip(siblings, siblings.dropFirst()).compactMap { before, after in separators.contains(before) ? after : nil }
        }
        let separated = Set(separatedIDs)
        return Topology(
            titles: titles,
            taken: taken,
            sections: sections,
            lists: lists,
            indexed: indexed,
            marked: marked,
            tabs: tabs,
            columned: columned,
            inside: inside,
            beneath: beneath,
            parentOf: parentOf,
            separated: separated,
            entries: entries,
        )
    }

    // --- [ADDRESSING]

    private func address(_ topology: Topology, withheld: (String) -> URL?, intern: (Locator) -> Int) -> [Address] {
        let grouped = Dictionary(grouping: topology.entries) { entry in hierarchy.owners[entry.element.id] ?? entry.element.id }
        return grouped.flatMap { owner, group in
            let container = hierarchy.locators[owner] ?? Locator(steps: [])
            let counts: [Locator.Step: Int] = Dictionary(
                group.compactMap { entry in
                    entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in
                        (Locator.Step(role: .element(entry.element.role ?? .unknown), key: key), 1)
                    }
                },
                uniquingKeysWith: +,
            )
            let steps = Locator.Step.distinguish(
                group.map { entry in
                    let step = entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in
                        Locator.Step(role: .element(entry.element.role ?? .unknown), key: key)
                    }
                    let caption = step.flatMap { key in counts[key, default: 0] > 1 ? topology.sections[entry.element.id] : nil }
                    let label = caption.flatMap { section in entry.label.map { label in Control.Label(text: "\(section) \(label.text)", source: label.source) } } ?? entry.label
                    return entry.element.identify(by: label, withholding: withheld)
                }
            )
            return zip(group, steps).map { entry, step in
                let locator = container.appending(step)
                return Address(owner: owner, entry: entry, locator: locator, ref: intern(locator))
            }
        }
    }

    // --- [PROJECTION]

    private func presentation(_ entry: Entry, topology: Topology) -> Control.Presentation {
        let element = entry.element
        let frames = (entry.set ?? [element]).compactMap { shown -> CGRect? in
            let areas = sequence(first: shown.id) { id in hierarchy.parents[id] }.dropFirst().prefix(held.count)
                .compactMap { id in held[id] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
            return shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }.flatMap { visible in visible.isEmpty ? nil : visible }
        }
        let labels = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != entry.label?.text }
        let stopParent = topology.parentOf[element.id]
        let ancestors = sequence(first: element.id) { child in hierarchy.parents[child] }.prefix(held.count)
        let section: String? = ancestors.prefix { scope in scope != stopParent }.lazy.compactMap { scope in topology.sections[scope] }.first
        return Control.Presentation(
            label: entry.label,
            labels: labels.isEmpty ? nil : labels,
            section: section,
            help: entry.set == nil ? element.text(.help) : nil,
            frame: frames.first.map { first in frames.dropFirst().reduce(first) { union, frame in union.union(frame) } },
        )
    }

    private func interaction(
        _ entry: Entry,
        topology: Topology,
        opens: Int?,
        listed: [AccessibilityElement],
        optionRefs: [Int],
    ) -> Control.Interaction {
        let element = entry.element
        let kind = entry.kind
        let role = element.role ?? .unknown
        let disclosable = topology.beneath[element.id]?.contains { cell in cell.role == .disclosureTriangle } == true
        let opensMenu = opens != nil || element.opensPopup || role == .comboBox
        let expandable = opensMenu || element.values[.linkedUIElements]?.elements.isEmpty == false || kind == .row || role == .disclosureTriangle
        let disclosing = kind == .row ? element.flag(.disclosing).flatMap { open in open || disclosable ? open : nil } : nil
        let universal: [NSAccessibility.Action] = [.raise, .scrollToVisibleAction]
        let unstated = kind.defaultActions.union(opensMenu ? universal : universal + [.showMenu])
        let actions = element.actions.filter { action in !unstated.contains(action) }.map { action in element.descriptions[action] ?? action.rawValue }
        let options = zip(listed, optionRefs).compactMap { option, ref in
            option.optionText(recognized: recognizedLabels[option.id]).map { text in Control.Option(label: text, ref: ref, help: option.text(.help)) }
        }
        let selection = listed.first { option in option.statesSelection ? option.values[.value]?.number == 1 || option.flag(.selected) == true : topology.marked.contains(option.id) }
        let chosen = selection ?? (role == .popUpButton ? element.text(.value).flatMap { text in listed.first { option in option.optionText(recognized: recognizedLabels[option.id]) == text } } : nil)
        let read = element.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
        let measureFallback = (topology.inside[element.id] ?? []).lazy.compactMap { unitElement in unitElement.text(.value) }.first.map(AttributeValue.text(value:))
        let value: AttributeValue? =
            switch (kind, element.subrole) {
                case (_, .some(.secureTextField)): nil
                case (.toggle, _): read ?? .bool(value: false)
                case (.choice, _): chosen.flatMap { option in option.optionText(recognized: recognizedLabels[option.id]) }.map(AttributeValue.text(value:)) ?? read
                case (.measure, _): read ?? measureFallback
                default: kind.holdsValueAttribute ? read : nil
            }
        let selectedAttribute = element.flag(.selected)
        let tabMarked = selectedAttribute == nil && topology.tabs[element.id].flatMap { tab in held[tab]?.values[.value]?.element } == element.id
        let selected: Control.Evidence? =
            switch (kind, role, selectedAttribute == true, tabMarked) {
                case (.row, _, true, _): .attribute
                case (.row, _, false, _): nil
                case (.item, .menuItem, _, _): element.text(.menuItemMarkChar) != nil ? .marked : nil
                case (_, _, true, _): .attribute
                case (_, _, false, true): .marked
                case (_, _, false, false): nil
            }
        return Control.Interaction(
            value: value,
            enabled: element.flag(.enabled),
            focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil,
            selected: selected,
            options: options.isEmpty ? nil : options,
            range: Control.Range(element),
            opens: opens,
            opensPopup: element.opensPopup ? true : nil,
            popup: element.text(.popupValue).flatMap(Control.Popup.init(rawValue:)),
            expanded: expandable ? element.flag(.expanded) ?? disclosing : nil,
            actions: actions.isEmpty ? nil : actions,
            alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil,
            invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)),
            required: element.flag(.required),
            current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)),
        )
    }

    private func collection(_ entry: Entry, topology: Topology, refs: [Int: Int]) -> Control.Collection {
        let element = entry.element
        let kind = entry.kind
        let level: Int? = kind == .row ? element.values[.disclosureLevel]?.integer : nil
        let index: Int? = kind == .row ? (element.values[.index]?.integer ?? topology.indexed[element.id]) : nil
        let parentRef: Int? = topology.parentOf[element.id].flatMap { parent in refs[parent] }
        let disclosedBy: Int? = element.values[.disclosedByRow]?.element.flatMap { row in refs[row] }
        let total: Int? = kind == .collection ? (element.rows ?? topology.lists[element.id]?.count) : nil
        let sortDirection: NSAccessibility.SortDirectionValue? = element.text(.sortDirection).map(NSAccessibility.SortDirectionValue.init(rawValue:))
        let scrollArea: AccessibilityElement? = hierarchy.parents[element.id].flatMap { parent in held[parent] }
        return Control.Collection(
            level: level,
            index: index,
            parent: parentRef,
            disclosedBy: disclosedBy,
            total: total,
            sort: Control.Sort(sortDirection),
            column: topology.columned[element.id],
            scroll: Control.Scroll(area: scrollArea, in: held),
        )
    }

    private func text(_ entry: Entry, refs: [Int: Int]) -> Control.Text {
        let element = entry.element
        let singleRange: [AttributeValue]? = element.values[.selectedTextRange].map { range in [range] }
        let ranges: [AttributeValue] = element.values[.selectedTextRanges]?.list ?? singleRange ?? []
        let characters = element.values[.numberOfCharacters]?.integer ?? Int.max
        let textRanges: [Control.TextRange] = ranges.compactMap { value in
            value.range.flatMap { range in
                let location = max(0, range.location)
                guard location <= characters else { return nil }
                return Control.TextRange(location: location, length: min(max(0, range.length), characters - location))
            }
        }
        return Control.Text(
            placeholder: element.text(.placeholderValue),
            selectedTextRanges: textRanges.isEmpty ? nil : textRanges,
            numberOfCharacters: entry.kind == .text ? element.values[.numberOfCharacters]?.integer : nil,
            insertionPointLineNumber: element.values[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line },
            runs: element.subrole == .secureTextField ? nil : snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) },
        )
    }

    func build(withheld: (String) -> URL?, intern: (Locator) -> Int) -> Built {
        let topology = discover()
        let addressed = address(topology, withheld: withheld, intern: intern)
        let refs = Dictionary(hierarchy.scopes.map { scope in (scope.element.id, scope.ref) } + addressed.map { address in (address.entry.element.id, address.ref) }) { first, _ in first }
        let built: [(owner: Int, control: Control, located: [(ref: Int, element: Int)])] = addressed.map { address in
            let entry = address.entry
            let element = entry.element
            let role = element.role ?? .unknown
            let menus = element.elementChildren.compactMap { child in held[child] }
            let opened = zip(menus, Locator.Step.distinguish(menus.map { menu in menu.identify(by: menu.label(recognized: recognizedLabels[menu.id]), withholding: withheld) }))
                .first { menu, _ in menu.role == .menu }.map { menu, step in (ref: intern(address.locator.appending(step)), element: menu.id) }
            let listed: [AccessibilityElement] =
                switch (entry.set, role) {
                    case (.some(let members), _): members
                    case (.none, .tabGroup): element.tabs(in: held)
                    case (.none, .radioGroup): menus
                    case (.none, .popUpButton), (.none, .comboBox):
                        (topology.inside[element.id] ?? []).filter { option in
                            option.elementChildren.isEmpty && option.role != .button && option.optionText(recognized: recognizedLabels[option.id]) != nil
                        }
                    case (.none, _): []
                }
            let optionRefs = Locator.Step.distinguish(
                listed.map { option in
                    let key = option.optionText(recognized: recognizedLabels[option.id]).flatMap { text in Locator.Step.Key.label(folding: text, withholding: withheld) }
                    return (role: option.role ?? .unknown, keys: [key].compactMap(\.self))
                }
            ).map { step in intern(address.locator.appending(step)) }
            let control = Control(
                ref: address.ref,
                locator: address.locator,
                kind: entry.kind,
                role: role,
                subrole: element.subrole,
                presentation: presentation(entry, topology: topology),
                interaction: interaction(entry, topology: topology, opens: opened?.ref, listed: listed, optionRefs: optionRefs),
                menu: Control.Menu(
                    mark: entry.kind == .item ? element.text(.menuItemMarkChar) : nil,
                    shortcut: entry.kind == .item ? Control.Shortcut(element) : nil,
                    separated: topology.separated.contains(element.id) ? true : nil,
                    alternate: element.values[.menuItemPrimaryUIElement]?.element.flatMap { item in item == element.id ? nil : refs[item] },
                ),
                collection: collection(entry, topology: topology, refs: refs),
                text: text(entry, refs: refs),
            )
            let located: [(ref: Int, element: Int)] =
                [(ref: address.ref, element: element.id)]
                + zip(optionRefs, listed.map(\.id)).map { ref, member in (ref: ref, element: member) } + [opened].compactMap(\.self)
            return (owner: address.owner, control: control, located: located)
        }
        let byOwner = Dictionary(grouping: built, by: \.owner).mapValues { entries in entries.map(\.control) }
        return Built(refs: refs, titles: topology.titles, taken: topology.taken, byOwner: byOwner, located: built.flatMap(\.located))
    }
}
