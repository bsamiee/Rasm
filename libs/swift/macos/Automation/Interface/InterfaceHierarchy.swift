import AppKit
@unsafe @preconcurrency import ApplicationServices.HIServices
import CasePathsCore
import CoreGraphics
import Foundation
import KeyLayout
import OrderedCollections
import RegexBuilder
import Synchronization
import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct InterfaceHierarchy: Sendable {
    // --- [TYPES]

    struct SynthesizedRegion: Sendable {
        let head: Element
        let members: [Element]
        let hosted: Bool
        let recognizedLabels: [Int: RecognizedText]
    }

    struct BuiltControls: Sendable {
        let refs: [Int: Int]
        let titles: Set<Int>
        let taken: Set<Int>
        let byOwner: [Int: [Control]]
        let located: [(ref: Int, element: Int)]
    }

    // --- [CONSTANTS]

    private static let unitRegexCache: Mutex<[String: Regex<Substring>]> = Mutex([:])

    // --- [PROPERTIES]

    let walked: [Int: Int]
    let parents: [Int: Int]
    let lineage: [Int: (owner: Int?, inner: [Int])]
    let owners: [Int: Int]
    let contents: [Element]
    let members: [Int: [Element]]
    let scopes: [(element: Element, kind: Container.Kind, locator: Locator, ref: Int)]
    let locators: [Int: Locator]

    // --- [OPERATIONS]

    static func synthesizeDrawnElements(
        snapshot: AccessibilitySnapshot,
        read: [Int: Element],
    ) -> (regions: [SynthesizedRegion], held: [Int: Element], roots: OrderedSet<Int>, recognizedLabels: [Int: RecognizedText]) {
        let described: Set<CGWindowID> = snapshot.described
        let opaque: [CGWindowID: Int] = snapshot.opaqueContainers(excluding: described)
        let undescribed: [InstanceState.Window] = snapshot.undescribed(excluding: described, opaque: opaque)
        let popUps: Set<CGWindowID> = Set(undescribed.filter { row in AccessibilitySnapshot.isPopUpLevel(row.layer) }.map(\.number))
        let geometry: (CGRect) -> [NSAccessibility.Attribute: AttributeValue] = { frame in
            [.position: .point(value: frame.origin), .size: .size(value: frame.size)]
        }
        let regions: [SynthesizedRegion] = undescribed.map { row in
            let id = ~(Int(row.number) << 32)
            let menu = popUps.contains(row.number)
            let items: [RecognizedText] =
                menu
                ? (snapshot.recognized[row.number] ?? [])
                    .filter { line in !line.trailing }
                    .sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
                : []
            let synthesizedItems: [(element: Element, recognized: RecognizedText?)] =
                menu
                ? items.enumerated().map { offset, line in
                    let itemID = id - 1 - offset
                    let values = geometry(line.frame).merging([.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .enabled: .bool(value: line.enabled)]) { _, stated in stated }
                    return (Element(id: itemID, values: values, window: row.number), line)
                }
                : [(Element(id: id - 1, values: geometry(row.frame), window: row.number), nil)]
            let shown = synthesizedItems.map(\.element)
            let recognizedLabels = Dictionary(
                uniqueKeysWithValues: synthesizedItems.compactMap { entry in entry.recognized.map { line in (entry.element.id, line) } }
            )
            let content: [NSAccessibility.Attribute: AttributeValue] = [.children: .list(values: shown.map { member in .element(id: member.id) })]
            let window: [NSAccessibility.Attribute: AttributeValue?] = [
                .role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue),
                .title: row.title.map(AttributeValue.text(value:)),
                .position: .point(value: row.frame.origin),
                .size: .size(value: row.frame.size),
            ]
            let host: Element? = opaque[row.number].flatMap { hostID in read[hostID] }
            let synthetic = Element(
                id: id,
                values: window.compactMapValues(\.self).merging(content) { stated, _ in stated },
                window: row.number,
            )
            let head: Element =
                host.map { existing in
                    Element(
                        id: existing.id,
                        values: existing.values.merging(content) { _, drawn in drawn },
                        actions: existing.actions,
                        window: existing.window,
                        descriptions: existing.descriptions,
                        settable: existing.settable,
                        rows: existing.rows,
                    )
                } ?? synthetic
            return SynthesizedRegion(head: head, members: shown, hosted: host != nil, recognizedLabels: recognizedLabels)
        }
        let drawnElements: [Element] = regions.flatMap { region in [region.head] + region.members }
        let held: [Int: Element] = read.merging(drawnElements.map { element in (element.id, element) }) { _, drawn in drawn }
        let roots = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
        let labelPairs: [(Int, RecognizedText)] = regions.flatMap { region in
            region.recognizedLabels.map { entry in (entry.key, entry.value) }
        }
        let recognizedLabels: [Int: RecognizedText] = Dictionary(labelPairs) { first, _ in first }
        return (regions, held, roots, recognizedLabels)
    }

    static func buildRedactionMatcher(snapshot: AccessibilitySnapshot, held: [Int: Element]) -> (String) -> URL? {
        func words(_ text: String) -> [Substring] {
            text.split(whereSeparator: \.isWhitespace)
        }

        let home: URL = .homeDirectory
        let allDocuments: OrderedSet<URL> = OrderedSet(snapshot.documents + held.values.compactMap { element in element.text(.document).flatMap(URL.init(string:)) })
        let homePath = home.path(percentEncoded: false)
        let names: [(text: String, url: URL)] = allDocuments.flatMap { url -> [(String, URL)] in
            let name = url.lastPathComponent
            let base = url.deletingPathExtension().lastPathComponent
            let rawPath = url.path(percentEncoded: false)
            let baseEntry: [(String, URL)] = base != name ? [(base, url)] : []
            let tildeEntry: [(String, URL)] = rawPath.hasPrefix(homePath + "/") ? [("~" + String(rawPath.dropFirst(homePath.count)), url)] : []
            return [(name, url)] + baseEntry + [(rawPath, url)] + tildeEntry
        }
        let places: [(words: [Substring], url: URL)] = names.map { name in (words: words(name.text), url: name.url) }.filter { place in !place.words.isEmpty }
        return { text in
            let shown: [Substring] = words(text)
            return places.first { place in
                guard place.words.count <= shown.count else { return false }
                let limit = shown.count - place.words.count
                return (0...limit).contains { start in Array(shown[start..<(start + place.words.count)]) == place.words }
            }?.url
        }
    }

    static func walk(
        roots: OrderedSet<Int>,
        held: [Int: Element],
        snapshot: AccessibilitySnapshot,
        recognizedLabels: [Int: RecognizedText],
        under: [Int: Locator],
        withheld: (String) -> URL?,
        intern: (Locator) -> Int,
    ) -> Self {
        let traversed = Array(
            sequence(state: (pending: roots.reversed().map { root in (id: root, via: Optional<Int>.none) }, seen: Set<Int>())) { state -> (id: Int, via: Int?)? in
                while let next = state.pending.popLast() {
                    guard state.seen.insert(next.id).inserted, let element = held[next.id] else { continue }
                    let children = element.children(paging: snapshot.page)
                        .filter { child in held[child] != nil && !state.seen.contains(child) && !roots.contains(child) }
                    state.pending.append(contentsOf: children.reversed().map { child in (id: child, via: Optional(next.id)) })
                    return next
                }
                return nil
            }
        )
        let order = OrderedSet(traversed.map(\.id))
        let walked: [Int: Int] = Dictionary(uniqueKeysWithValues: traversed.compactMap { entry in entry.via.map { via in (entry.id, via) } })
        let parents: [Int: Int] = held.compactMapValues { element in element.values[.parent]?.element.flatMap { parent in held[parent]?.id } }.merging(walked) { stated, _ in stated }
        let kinds: [Int: Container.Kind] = held.compactMapValues { element in Container.Kind(element, root: roots.contains(element.id), in: snapshot) }
        let lineage: [Int: (owner: Int?, inner: [Int])] = held.mapValues { element in
            let inner: [Int] = Array(sequence(first: element.id) { child in parents[child] }.dropFirst().prefix(held.count).prefix(while: { scope in kinds[scope] == nil }))
            let ancestor: Int? = inner.last ?? element.id
            return (owner: ancestor.flatMap { bottom in parents[bottom] }.flatMap { scope in kinds[scope] == nil ? nil : scope }, inner: inner)
        }
        let owners: [Int: Int] = lineage.compactMapValues(\.owner)
        let contents: [Element] = order.compactMap { id in kinds[id] == nil ? held[id] : nil }
        let members: [Int: [Element]] = Dictionary(grouping: contents) { element in owners[element.id] ?? element.id }
        let unorderedContainers: [(place: Int, element: Element, kind: Container.Kind)] = held.values.compactMap { element in
            guard let place = order.firstIndex(of: element.id), let kind = kinds[element.id] else { return nil }
            return (place: place, element: element, kind: kind)
        }
        let containers: [(element: Element, kind: Container.Kind)] =
            unorderedContainers
            .sorted { first, second in first.place < second.place }
            .map { entry in (entry.element, entry.kind) }
        let siblingContainers: [[Element]] = Array(Dictionary(grouping: containers.map(\.element)) { element in owners[element.id] }.values)
        let placed: [Int: Locator.Step] = Dictionary(
            uniqueKeysWithValues: siblingContainers.flatMap { siblings in
                zip(
                    siblings.map(\.id),
                    Locator.Step.distinguish(siblings.map { element in element.identify(by: element.label(recognized: recognizedLabels[element.id]), withholding: withheld) }),
                )
            }
        )
        let scopes: [(element: Element, kind: Container.Kind, locator: Locator, ref: Int)] = containers.map { element, kind in
            let chain: [Int] = sequence(first: element.id) { scope in owners[scope] }.prefix(held.count).reversed()
            let named: Locator? = chain.first.flatMap { root in under[root] }
            let locator: Locator = chain.dropFirst(named == nil ? 0 : 1).compactMap { scope in placed[scope] }.reduce(named ?? Locator(steps: [])) { locator, step in locator.appending(step) }
            return (element, kind, locator, intern(locator))
        }
        let locators: [Int: Locator] = Dictionary(uniqueKeysWithValues: scopes.map { scope in (scope.element.id, scope.locator) })
        return Self(walked: walked, parents: parents, lineage: lineage, owners: owners, contents: contents, members: members, scopes: scopes, locators: locators)
    }

    static func buildControls(
        snapshot: AccessibilitySnapshot,
        held: [Int: Element],
        hierarchy: Self,
        recognizedLabels: [Int: RecognizedText],
        locale: Locale,
        withheld: (String) -> URL?,
        intern: (Locator) -> Int,
    ) -> BuiltControls {
        let parents = hierarchy.parents
        let owners = hierarchy.owners
        let titles: Set<Int> = Set(snapshot.elements.compactMap { element in element.values[.titleUIElement]?.element.flatMap { title in title == parents[element.id] ? nil : title } })
        let operable: [Element] = hierarchy.contents.filter { member in !titles.contains(member.id) }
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
        let measured: Set<Int> = Set(snapshot.elements.compactMap { element in element.text(.value)?.prefixMatch(of: unit).map { _ in element.id } })
        let sectionObjectKey = AccessibilitySectionKey.object
        let sectionDescriptionKey = AccessibilitySectionKey.description
        let sectionPairs: [(Int, String)] = held.values.flatMap { element -> [AttributeValue] in element.values[.sections]?.list ?? [] }.compactMap { section in
            guard let fields = section.record,
                let object = fields[sectionObjectKey]?.element,
                let description = fields[sectionDescriptionKey]?.text,
                !description.isEmpty
            else { return nil }
            return (object, description)
        }
        let sections: [Int: String] = Dictionary(sectionPairs) { first, _ in first }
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
        let classes: [Int: Control.Kind] = own.merging(rowKinds) { _, row in row }
        let marked: Set<Int> = Set(operable.filter { member in member.text(.value) != nil && !measured.contains(member.id) }.map(\.id))
        let tabs: [Int: Int] = Dictionary(operable.flatMap { member in (member.role == .tabGroup ? member.tabs(in: held) : []).map { tab in (tab.id, member.id) } }) { first, _ in first }
        let columns: [Int: [Element]] = Dictionary(grouping: operable.filter { member in member.role == .column }) { column in parents[column.id] ?? column.id }
        let headers: [Int: [Int: String]] = columns.mapValues { columns in
            let headered = columns.compactMap { column -> (Int, String)? in
                guard let id = column.values[.header]?.element,
                    let title = held[id]?.label(recognized: recognizedLabels[id])?.text,
                    !title.isEmpty
                else { return nil }
                return (column.id, title)
            }
            return Dictionary(headered) { first, _ in first }
        }
        let headed: [Int: String] = Dictionary(
            operable.compactMap { member in
                member.role == .cell ? (parents[member.id].flatMap { table in headers[table]?[member.id] } ?? member.text(.header)).map { header in (member.id, header) } : nil
            }
        ) { first, _ in first }
        let placements: [(element: Element, parent: Int?, consumer: Int?, column: String?)] = operable.map { member in
            let inner: [Int] = hierarchy.lineage[member.id]?.inner ?? []
            let parent: Int? = zip([member.id] + inner, inner).lazy.compactMap { below, scope in
                guard let container = classes[scope], container == .row || container == .collection else { return nil }
                return container == .collection && classes[below] == .row && !inner.dropFirst().contains(scope) ? scope : (container == .row ? scope : nil)
            }.first
            let consumer: Int? = inner.lazy.compactMap { scope in
                let role: NSAccessibility.Role? = held[scope]?.role
                return (classes[scope] == .choice && (role == .popUpButton || role == .comboBox)) || classes[scope] == .measure ? scope : nil
            }.first
            let column: String? = ([member.id] + inner).lazy.compactMap { scope in headed[scope] }.first
            return (member, parent, consumer, column)
        }
        let columned: [Int: String] = Dictionary(uniqueKeysWithValues: placements.compactMap { entry in entry.column.map { column in (entry.element.id, column) } })
        let enclosed: [(element: Element, consumer: Int)] = placements.compactMap { entry in entry.consumer.map { consumer in (entry.element, consumer) } }
        let inside: [Int: [Element]] = Dictionary(grouping: enclosed, by: \.consumer).mapValues { pairs in pairs.map(\.element) }
        let parented: [(element: Element, parent: Int)] = placements.compactMap { entry in entry.parent.map { parent in (entry.element, parent) } }
        let beneath: [Int: [Element]] = Dictionary(grouping: parented, by: \.parent).mapValues { pairs in pairs.map(\.element) }
        let parentOf: [Int: Int] = Dictionary(uniqueKeysWithValues: parented.map { entry in (entry.element.id, entry.parent) })
        let consumed: Set<Int> = Set(enclosed.map(\.element.id))
        let classified: [(element: Element, kind: Control.Kind)] = operable.compactMap { member in consumed.contains(member.id) ? nil : classes[member.id].map { kind in (member, kind) } }
        let taken: Set<Int> = consumed.union(classified.map(\.element.id))
        let candidates: [Element] = classified.filter { entry in entry.element.statesSelection || entry.kind == .action && entry.element.role == .button }.map(\.element)
        let siblingGroups: [[Element]] = Array(Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }.values)
        let sets: [[Element]] = siblingGroups.flatMap { siblings in
            let candidates = siblings.filter { element in element.role == .radioButton || element.subrole == .segment }
            let segmented: [[Element]] = Array(
                sequence(state: candidates[...]) { slice -> [Element]? in
                    guard let first = slice.first else { return nil }
                    let run = Array(slice.prefix { element in element.role == first.role && element.subrole == first.subrole })
                    slice = slice.dropFirst(run.count)
                    return run
                }
            )
            let radios: [[Element]] = segmented.filter { group in group.count >= 2 }
            let buttons: [Element] = siblings.filter { element in element.role == .button && element.actions.contains(.press) }
            let choices: [[Element]] = buttons.count >= 2 && buttons.count == siblings.count ? [buttons] : []
            return radios + choices
        }
        let leaders: [Int: [Element]] = Dictionary(uniqueKeysWithValues: sets.compactMap { set in set.first.map { leader in (leader.id, set) } })
        let followers: Set<Int> = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries: [(element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?)] = classified.compactMap { element, kind in
            guard !followers.contains(element.id) else { return nil }
            let caption: Control.Label? = element.caption(in: held)
            let fallback: [NSAccessibility.Attribute] =
                switch (kind, element.role) {
                    case (.action, _), (.toggle, _), (.item, _): [.value, .roleDescription]
                    case (_, .staticText): [.value]
                    default: [.roleDescription]
                }
            let cell: Control.Label? = element.rowLabel(over: beneath[element.id] ?? [], in: held)
            let named: Control.Label? = kind == .label ? nil : element.label(recognized: recognizedLabels[element.id]) ?? caption ?? fallback.lazy.compactMap(element.labelled).first
            let label: Control.Label? = kind == .row ? cell : named
            let set: [Element]? = leaders[element.id]
            return (element, set != nil ? .choice : kind, set, label)
        }
        let grouped = Dictionary(grouping: entries) { entry in owners[entry.element.id] ?? entry.element.id }
        let addressed: [(owner: Int, element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?, locator: Locator, ref: Int)] = grouped.flatMap { owner, group in
            let container: Locator = hierarchy.locators[owner] ?? Locator(steps: [])
            let counts: [Locator.Step: Int] = Dictionary(
                group.compactMap { element, _, _, label in
                    label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in (Locator.Step(role: .element(element.role ?? .unknown), key: key), 1) }
                },
                uniquingKeysWith: +,
            )
            let named = group.map { element, kind, set, label in
                let key: Locator.Step.Key? = label.flatMap { label in .label(folding: label.text) }
                let shared: Bool = key.map { key in counts[Locator.Step(role: .element(element.role ?? .unknown), key: key), default: 0] > 1 } == true
                return (element: element, kind: kind, set: set, label: label, caption: shared ? sections[element.id] : nil)
            }
            let steps: [Locator.Step] = Locator.Step.distinguish(
                named.map { entry in
                    let resolvedLabel = entry.caption.flatMap { section in entry.label.map { label in Control.Label(text: "\(section) \(label.text)", source: label.source) } } ?? entry.label
                    return entry.element.identify(by: resolvedLabel, withholding: withheld)
                }
            )
            return zip(named, steps).map { entry, step in
                let locator: Locator = container.appending(step)
                return (owner, entry.element, entry.kind, entry.set, entry.label, locator, intern(locator))
            }
        }
        let refs: [Int: Int] = Dictionary(
            hierarchy.scopes.map { scope in (scope.element.id, scope.ref) } + addressed.map { entry in (entry.element.id, entry.ref) }
        ) { first, _ in first }
        let separators: Set<Int> = Set(
            operable.filter { member in
                guard case .menuItem? = member.role, case false? = member.flag(.enabled) else { return false }
                return member.label(recognized: recognizedLabels[member.id]) == nil && member.elementChildren.isEmpty
            }.map(\.id)
        )
        let separatorParents: Set<Int> = Set(separators.compactMap { separator in parents[separator] })
        let parentChildren: [[Int]] = separatorParents.compactMap { parent in held[parent]?.elementChildren }
        let separatedEntries: [Int] = parentChildren.flatMap { siblings in
            zip(siblings, siblings.dropFirst()).compactMap { before, after in separators.contains(before) ? after : nil }
        }
        let separated: Set<Int> = Set(separatedEntries)
        let masks: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (.function, .function)]
        let built: [(owner: Int, control: Control, located: [(ref: Int, element: Int)])] = addressed.map { owner, element, kind, set, label, locator, ref in
            let menus: [Element] = element.elementChildren.compactMap { child in held[child] }
            let opened: (ref: Int, element: Int)? = zip(
                menus,
                Locator.Step.distinguish(menus.map { menu in menu.identify(by: menu.label(recognized: recognizedLabels[menu.id]), withholding: withheld) }),
            ).first { menu, _ in menu.role == .menu }.map { menu, keyed in (ref: intern(locator.appending(keyed)), element: menu.id) }
            let opens: Int? = opened?.ref
            let disclosable: Bool = beneath[element.id]?.contains { cell in cell.role == .disclosureTriangle } == true
            let role: NSAccessibility.Role = element.role ?? .unknown
            let opensMenu: Bool = opens != nil || element.opensPopup || role == .comboBox
            let expandable: Bool = opensMenu || element.values[.linkedUIElements]?.elements.isEmpty == false || kind == .row || role == .disclosureTriangle
            let disclosing: Bool? = kind == .row ? element.flag(.disclosing).flatMap { open in open || disclosable ? open : nil } : nil
            let listed: [Element] =
                switch (set, role) {
                    case (.some(let members), _): members
                    case (.none, .tabGroup): element.tabs(in: held)
                    case (.none, .radioGroup): element.elementChildren.compactMap { child in held[child] }
                    case (.none, .popUpButton), (.none, .comboBox):
                        (inside[element.id] ?? []).filter { option in option.elementChildren.isEmpty && option.role != .button && option.optionText(recognized: recognizedLabels[option.id]) != nil }
                    case (.none, _): []
                }
            let optionRefs: [Int] = Locator.Step.distinguish(
                listed.map { option in
                    let optionKey = option.optionText(recognized: recognizedLabels[option.id]).flatMap { text in Locator.Step.Key.label(folding: text, withholding: withheld) }
                    return (role: option.role ?? .unknown, keys: [optionKey].compactMap(\.self))
                }
            ).map { step in intern(locator.appending(step)) }
            let area: Element? = parents[element.id].flatMap { parent in held[parent] }.flatMap { parent in parent.role == .scrollArea ? parent : nil }
            let room: (content: CGSize, shown: CGSize)? = area.flatMap { area in
                guard let content = area.values[.contentSize]?.size, let shown = area.frame?.size else { return nil }
                return (content, shown)
            }
            let scrollAxes: [(NSAccessibility.Attribute, KeyPath<CGSize, CGFloat>)] = [(.horizontalScrollBar, \.width), (.verticalScrollBar, \.height)]
            let barEntries: [(NSAccessibility.Attribute, Double)] = scrollAxes.compactMap { attribute, axis in
                let overflows: Bool = room.map { room in room.content[keyPath: axis] > room.shown[keyPath: axis] } ?? true
                guard overflows else { return nil }
                return area?.values[attribute]?.element.flatMap { bar in held[bar]?.values[.value]?.number }.map { position in (attribute, position) }
            }
            let bars: [NSAccessibility.Attribute: Double] = Dictionary(uniqueKeysWithValues: barEntries)
            let universal: [NSAccessibility.Action] = [.raise, .scrollToVisibleAction]
            let unstated: Set<NSAccessibility.Action> = kind.defaultActions.union(opensMenu ? universal : universal + [.showMenu])
            let actions: [String] = element.actions.filter { action in !unstated.contains(action) }.map { action in element.descriptions[action] ?? action.rawValue }
            let ranges: [AttributeValue] = element.values[.selectedTextRanges]?.list ?? element.values[.selectedTextRange].map { range in [range] } ?? []
            let characters: Int = element.values[.numberOfCharacters]?.integer ?? Int.max
            let textRanges: [Control.TextRange] = ranges.compactMap { value in
                value.range.flatMap { range in
                    let location = max(0, range.location)
                    let length = min(max(0, range.length), max(0, characters - location))
                    return location <= characters ? Control.TextRange(location: location, length: length) : nil
                }
            }
            let rowCount: Int? = element.rows ?? lists[element.id]?.count
            let options: [Control.Option] = zip(listed, optionRefs).compactMap { option, ref in
                option.optionText(recognized: recognizedLabels[option.id]).map { text in Control.Option(label: text, ref: ref, help: option.text(.help)) }
            }
            let selection: Element? = listed.first { option in option.statesSelection ? option.values[.value]?.number == 1 || option.flag(.selected) == true : marked.contains(option.id) }
            let chosen: Element? =
                selection ?? (role == .popUpButton ? element.text(.value).flatMap { text in listed.first { option in option.optionText(recognized: recognizedLabels[option.id]) == text } } : nil)
            let read: AttributeValue? = element.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            let measureFallback: AttributeValue? = (inside[element.id] ?? []).lazy.compactMap { unitElement in unitElement.text(.value) }.first.map { text in
                AttributeValue.text(value: text)
            }
            let value: AttributeValue? =
                switch (kind, element.subrole) {
                    case (.text, .some(.secureTextField)): nil
                    case (.toggle, _): read ?? .bool(value: false)
                    case (.choice, _): chosen.flatMap { option in option.optionText(recognized: recognizedLabels[option.id]) }.map(AttributeValue.text(value:)) ?? read
                    case (.measure, _): read ?? measureFallback
                    default: kind.holdsValueAttribute ? read : nil
                }
            let tabMarked: Bool = element.flag(.selected) == nil && tabs[element.id].flatMap { tab in held[tab]?.values[.value]?.element } == element.id
            let defaultSelected: Control.Evidence? =
                switch (element.flag(.selected) == true, tabMarked) {
                    case (true, _): .attribute
                    case (false, true): .marked
                    case (false, false): nil
                }
            let selected: Control.Evidence? =
                switch (kind, role, value) {
                    case (.row, _, _): element.flag(.selected) == true ? .attribute : nil
                    case (.item, .menuItem, _): element.text(.menuItemMarkChar) != nil ? .marked : nil
                    case (_, _, _): defaultSelected
                }
            let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: element.values[.menuItemCmdModifiers]?.integer ?? 0))
            let cmdCharKey: Key? = element.text(.menuItemCmdChar).flatMap { text in
                text.count == 1 ? text.first.map { character in Key.Special(character: character).map(Key.special) ?? .character(character) } : nil
            }
            let virtualKeyCode: Int? = element.values[.menuItemCmdVirtualKey]?.integer
            let glyphCode: Int? = element.values[.menuItemCmdGlyph]?.integer
            let cmdVirtualKey: Key? = virtualKeyCode.map { code in
                let keyCode = CGKeyCode(clamping: code)
                let special: Key.Special? =
                    glyphCode.flatMap(Key.Special.init(glyph:))
                    ?? Key.Special.allCases.first { candidate in candidate.codes.key == keyCode }
                return special.map(Key.special) ?? .code(keyCode)
            }
            let key: Key? = cmdCharKey ?? cmdVirtualKey
            let modifiers: [Modifier] = (mask.contains(.noCommand) ? [] : [.command]) + masks.filter { pair in mask.contains(pair.mask) }.map(\.modifier)
            let frames: [CGRect] = (set ?? [element]).compactMap { shown in
                let ancestors: [Int] = Array(sequence(first: shown.id) { id in parents[id] }.dropFirst().prefix(held.count))
                let areas: [CGRect] = ancestors.compactMap { id in held[id] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
                return shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }.flatMap { visible in visible.isEmpty ? nil : visible }
            }
            let inputs: [String] = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != label?.text }
            let primary: Int? = element.values[.menuItemPrimaryUIElement]?.element.flatMap { item in item == element.id ? nil : refs[item] }
            let control = Control(
                ref: ref,
                locator: locator,
                kind: kind,
                role: role,
                subrole: element.subrole,
                group: role == .group ? true : nil,
                label: label,
                labels: inputs.isEmpty ? nil : inputs,
                section: sequence(first: element.id) { child in parents[child] }.prefix(held.count).prefix { scope in scope != parentOf[element.id] }.lazy.compactMap { scope in sections[scope] }
                    .first,
                value: value,
                enabled: element.flag(.enabled),
                focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil,
                selected: selected,
                help: set == nil ? element.text(.help) : nil,
                frame: frames.first.map { first in frames.dropFirst().reduce(first) { union, frame in union.union(frame) } },
                positional: locator.positional,
                options: options.isEmpty ? nil : options,
                range: Control.Range(element),
                mark: kind == .item ? element.text(.menuItemMarkChar) : nil,
                shortcut: kind == .item ? key.map { key in Control.Shortcut(key: key, modifiers: modifiers) } : nil,
                opens: opens,
                opensPopup: element.opensPopup ? true : nil,
                popup: element.text(NSAccessibility.Attribute(rawValue: kAXPopupValueAttribute)).flatMap(Control.Popup.init(rawValue:)),
                separated: separated.contains(element.id) ? true : nil,
                alternate: primary,
                placeholder: element.text(.placeholderValue),
                level: kind == .row ? element.values[.disclosureLevel]?.integer : nil,
                index: kind == .row ? element.values[.index]?.integer ?? indexed[element.id] : nil,
                parent: parentOf[element.id].flatMap { parent in refs[parent] },
                expanded: expandable ? element.flag(.expanded) ?? disclosing : nil,
                actions: actions.isEmpty ? nil : actions,
                alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil,
                disclosedBy: element.values[.disclosedByRow]?.element.flatMap { row in refs[row] },
                total: kind == .collection ? rowCount : nil,
                sort: Control.Sort(element.text(.sortDirection).map(NSAccessibility.SortDirectionValue.init(rawValue:))),
                column: columned[element.id],
                scroll: area.map { area in Control.Scroll(contentSize: area.values[.contentSize]?.size, horizontalScrollBar: bars[.horizontalScrollBar], verticalScrollBar: bars[.verticalScrollBar]) },
                selectedTextRanges: textRanges.isEmpty ? nil : textRanges,
                numberOfCharacters: kind == .text ? element.values[.numberOfCharacters]?.integer : nil,
                insertionPointLineNumber: element.values[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line },
                runs: snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) },
                invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)),
                required: element.flag(.required),
                current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)),
            )
            return (
                owner: owner,
                control: control,
                located: [(ref: ref, element: element.id)] + zip(optionRefs, listed.map(\.id)).map { ref, member in (ref: ref, element: member) } + [opened].compactMap(\.self),
            )
        }
        let byOwner: [Int: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { entries in entries.map(\.control) }
        return BuiltControls(refs: refs, titles: titles, taken: taken, byOwner: byOwner, located: built.flatMap(\.located))
    }

    static func buildContainers(
        snapshot: AccessibilitySnapshot,
        held: [Int: Element],
        hierarchy: Self,
        recognizedLabels: [Int: RecognizedText],
        heads: Set<Int>,
        controls: BuiltControls,
    ) -> [Container] {
        let truncated: Set<Int> = Set(snapshot.truncated)
        let windowRows: [CGWindowID: InstanceState.Window] = Dictionary(snapshot.windows.map { row in (row.number, row) }) { first, _ in first }
        let popUpLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return hierarchy.scopes.map { element, kind, locator, ref in
            let inner: [Element] = hierarchy.members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let closed: Bool = kind == .menu && frame == nil
            let chain: [Int] = Array(sequence(first: element.id) { scope in hierarchy.owners[scope] }.prefix(held.count))
            let owned: CGWindowID? = chain.lazy.compactMap { scope in held[scope]?.window }.first
            let menuRows: [InstanceState.Window] =
                frame.map { rect in
                    snapshot.windows.filter { row in
                        row.onScreen && row.layer >= popUpLevel && abs(row.frame.width - rect.width) <= 2 && abs(row.frame.height - rect.height) <= 2
                    }
                } ?? []
            let enclosing: InstanceState.Window? = menuRows.min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
            let window: CGWindowID? = kind == .menu ? enclosing?.number ?? owned : owned ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in windowRows[number] }
            let title: String? = element.label(recognized: recognizedLabels[element.id])?.text
            let modal: Bool = element.flag(.modal) == true
            let shownText: [String] = inner.filter { member in
                member.role == .staticText && member.worded && !controls.titles.contains(member.id) && !controls.taken.contains(member.id)
            }.compactMap { member in member.text(.value) }
            let cut: Bool = truncated.contains(element.id) || inner.contains { member in truncated.contains(member.id) }
            let edited: Bool? = element.values[.closeButton]?.element.flatMap { button in held[button]?.flag(.edited) }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap { attribute in
                element.values[attribute]?.element.flatMap { button in controls.refs[button] }
            }
            return Container(
                ref: ref,
                locator: locator,
                kind: kind,
                title: title,
                help: element.text(.help),
                document: element.text(.document).flatMap(URL.init(string:)),
                edited: edited,
                fullScreen: element.flag(.fullScreen),
                minimized: element.flag(.minimized) ?? row?.minimized,
                loaded: element.flag(.loaded),
                loadingProgress: element.values[.loadingProgress]?.number,
                window: window,
                frame: frame,
                layer: row?.layer,
                closed: closed,
                modal: modal,
                prompting: modal && (kind.isPrompting || frame != nil),
                focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil,
                parent: hierarchy.owners[element.id].flatMap { owner in controls.refs[owner] },
                default: element.values[.defaultButton]?.element.flatMap { button in controls.refs[button] },
                cancel: element.values[.cancelButton]?.element.flatMap { button in controls.refs[button] },
                close: element.values[.closeButton]?.element.flatMap { button in controls.refs[button] },
                windowButtons: buttons.isEmpty ? nil : buttons,
                text: shownText,
                runs: snapshot.runs[element.id]?.map { run in run.referring(to: controls.refs, in: held) },
                truncated: cut,
                opaque: heads.contains(element.id) && kind != .menu,
                controls: controls.byOwner[element.id] ?? [],
            )
        }
    }
}
