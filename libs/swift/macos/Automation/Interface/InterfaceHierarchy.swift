internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct InterfaceHierarchy: Sendable {
    // --- [TYPES]

    struct SynthesizedRegion: Sendable {
        let head: AccessibilityElement
        let members: [AccessibilityElement]
        let hosted: Bool
        let recognizedLabels: [AccessibilityElement.ID: RecognizedText]
    }

    private enum ElementID {
        case region(window: CGWindowID)
        case member(window: CGWindowID, offset: Int)

        var index: AccessibilityElement.ID {
            let (window, slot): (CGWindowID, Int) =
                switch self {
                case .region(let window): (window, 0)
                case .member(let window, let offset): (window, offset + 1)
                }
            let memberBits = Int.bitWidth - CGWindowID.bitWidth - 1
            return AccessibilityElement.ID(rawValue: ~((Int(window) << memberBits) + slot))
        }
    }

    // --- [PROPERTIES]

    let parents: [AccessibilityElement.ID: AccessibilityElement.ID]
    let lineage: [AccessibilityElement.ID: (owner: AccessibilityElement.ID?, inner: [AccessibilityElement.ID])]
    let owners: [AccessibilityElement.ID: AccessibilityElement.ID]
    let contents: [AccessibilityElement]
    let members: [AccessibilityElement.ID: [AccessibilityElement]]
    let scopes: [(element: AccessibilityElement, kind: Container.Kind, locator: Locator, ref: Int)]
    let locators: [AccessibilityElement.ID: Locator]

    // --- [OPERATIONS]

    static func synthesizeDrawnElements(
        snapshot: AccessibilitySnapshot, read: [AccessibilityElement.ID: AccessibilityElement]
    ) -> (regions: [SynthesizedRegion], held: [AccessibilityElement.ID: AccessibilityElement], roots: OrderedSet<AccessibilityElement.ID>, recognizedLabels: [AccessibilityElement.ID: RecognizedText])
    {
        let described: Set<CGWindowID> = snapshot.described
        let opaque: [CGWindowID: AccessibilityElement.ID] = snapshot.opaqueContainers(excluding: described)
        let undescribed: [InstanceState.Window] = snapshot.undescribed(excluding: described, opaque: opaque)
        let popUps: Set<CGWindowID> = Set(undescribed.filter { row in AccessibilitySnapshot.isPopUpLevel(row.layer) }.map(\.number))
        let geometry: (CGRect) -> [NSAccessibility.Attribute: AttributeValue] = { frame in [.position: .point(value: frame.origin), .size: .size(value: frame.size)] }
        let regions: [SynthesizedRegion] = undescribed.map { row in
            let id = ElementID.region(window: row.number).index
            let menu = popUps.contains(row.number)
            let items: [RecognizedText] =
                menu
                ? (snapshot.recognized[row.number] ?? []).filter { line in !line.trailing }.sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
                : []
            let synthesizedItems: [(element: AccessibilityElement, recognized: RecognizedText?)] =
                menu
                ? items.enumerated().map { offset, line in
                    let itemID = ElementID.member(window: row.number, offset: offset).index
                    let values = geometry(line.frame).merging([.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .enabled: .bool(value: line.enabled)]) { _, stated in stated }
                    return (AccessibilityElement(id: itemID, values: values, window: row.number), line)
                } : [(AccessibilityElement(id: ElementID.member(window: row.number, offset: 0).index, values: geometry(row.frame), window: row.number), nil)]
            let shown = synthesizedItems.map(\.element)
            let recognizedLabels = Dictionary(uniqueKeysWithValues: synthesizedItems.compactMap { entry in entry.recognized.map { line in (entry.element.id, line) } })
            let content: [NSAccessibility.Attribute: AttributeValue] = [.children: .list(values: shown.map { member in .element(id: member.id) })]
            let window: [NSAccessibility.Attribute: AttributeValue?] = [
                .role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue), .title: row.title.map(AttributeValue.text(value:)), .position: .point(value: row.frame.origin),
                .size: .size(value: row.frame.size)
            ]
            let host: AccessibilityElement? = opaque[row.number].flatMap { hostID in read[hostID] }
            let synthetic = AccessibilityElement(id: id, values: window.compactMapValues(\.self).merging(content) { stated, _ in stated }, window: row.number)
            let head: AccessibilityElement =
                host.map { existing in
                    AccessibilityElement(
                        id: existing.id, values: existing.values.merging(content) { _, drawn in drawn }, actions: existing.actions, window: existing.window, descriptions: existing.descriptions,
                        settable: existing.settable, rows: existing.rows)
                } ?? synthetic
            return SynthesizedRegion(head: head, members: shown, hosted: host != nil, recognizedLabels: recognizedLabels)
        }
        let drawnElements: [AccessibilityElement] = regions.flatMap { region in [region.head] + region.members }
        let held: [AccessibilityElement.ID: AccessibilityElement] = read.merging(drawnElements.map { element in (element.id, element) }) { _, drawn in drawn }
        let roots = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
        let labelPairs: [(AccessibilityElement.ID, RecognizedText)] = regions.flatMap { region in region.recognizedLabels.map { entry in (entry.key, entry.value) } }
        let recognizedLabels: [AccessibilityElement.ID: RecognizedText] = Dictionary(labelPairs) { first, _ in first }
        return (regions, held, roots, recognizedLabels)
    }

    static func buildRedactionMatcher(snapshot: AccessibilitySnapshot, held: [AccessibilityElement.ID: AccessibilityElement]) -> (String) -> URL? {
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }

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
        roots: OrderedSet<AccessibilityElement.ID>, held: [AccessibilityElement.ID: AccessibilityElement], snapshot: AccessibilitySnapshot, recognizedLabels: [AccessibilityElement.ID: RecognizedText],
        under: [AccessibilityElement.ID: Locator], withheld: (String) -> URL?, intern: (Locator) -> Int
    ) -> Self {
        let traversed = Array(
            sequence(state: (pending: roots.reversed().map { root in (id: root, via: Optional<AccessibilityElement.ID>.none) }, seen: Set<AccessibilityElement.ID>())) {
                state -> (id: AccessibilityElement.ID, via: AccessibilityElement.ID?)? in
                while let next = state.pending.popLast() {
                    guard state.seen.insert(next.id).inserted, let element = held[next.id] else { continue }
                    let children = element.children(paging: snapshot.page).filter { child in held[child] != nil && !state.seen.contains(child) && !roots.contains(child) }
                    state.pending.append(contentsOf: children.reversed().map { child in (id: child, via: Optional(next.id)) })
                    return next
                }
                return nil
            })
        let order = OrderedSet(traversed.map(\.id))
        let walked: [AccessibilityElement.ID: AccessibilityElement.ID] = Dictionary(uniqueKeysWithValues: traversed.compactMap { entry in entry.via.map { via in (entry.id, via) } })
        let parents: [AccessibilityElement.ID: AccessibilityElement.ID] = held.compactMapValues { element in element.values[.parent]?.element.flatMap { parent in held[parent]?.id } }.merging(walked) {
            stated, _ in stated
        }
        let kinds: [AccessibilityElement.ID: Container.Kind] = held.compactMapValues { element in Container.Kind(element, root: roots.contains(element.id), in: snapshot) }
        let lineage: [AccessibilityElement.ID: (owner: AccessibilityElement.ID?, inner: [AccessibilityElement.ID])] = held.mapValues { element in
            let inner: [AccessibilityElement.ID] = Array(sequence(first: element.id) { child in parents[child] }.dropFirst().prefix(held.count).prefix(while: { scope in kinds[scope] == nil }))
            let ancestor: AccessibilityElement.ID? = inner.last ?? element.id
            return (owner: ancestor.flatMap { bottom in parents[bottom] }.flatMap { scope in kinds[scope] == nil ? nil : scope }, inner: inner)
        }
        let owners: [AccessibilityElement.ID: AccessibilityElement.ID] = lineage.compactMapValues(\.owner)
        let contents: [AccessibilityElement] = order.compactMap { id in kinds[id] == nil ? held[id] : nil }
        let members: [AccessibilityElement.ID: [AccessibilityElement]] = Dictionary(grouping: contents) { element in owners[element.id] ?? element.id }
        let containers: [(element: AccessibilityElement, kind: Container.Kind)] = order.compactMap { id in
            guard let element = held[id], let kind = kinds[id] else { return nil }
            return (element, kind)
        }
        let siblingContainers: [[AccessibilityElement]] = Array(Dictionary(grouping: containers.map(\.element)) { element in owners[element.id] }.values)
        let placed: [AccessibilityElement.ID: Locator.Step] = Dictionary(
            uniqueKeysWithValues: siblingContainers.flatMap { siblings in
                zip(siblings.map(\.id), Locator.Step.distinguish(siblings.map { element in element.identify(by: element.label(recognized: recognizedLabels[element.id]), withholding: withheld) }))
            })
        let scopes: [(element: AccessibilityElement, kind: Container.Kind, locator: Locator, ref: Int)] = containers.map { element, kind in
            let chain: [AccessibilityElement.ID] = sequence(first: element.id) { scope in owners[scope] }.prefix(held.count).reversed()
            let named: Locator? = chain.first.flatMap { root in under[root] }
            let locator: Locator = chain.dropFirst(named == nil ? 0 : 1).compactMap { scope in placed[scope] }.reduce(named ?? Locator(steps: [])) { locator, step in locator.appending(step) }
            return (element, kind, locator, intern(locator))
        }
        let locators: [AccessibilityElement.ID: Locator] = Dictionary(uniqueKeysWithValues: scopes.map { scope in (scope.element.id, scope.locator) })
        return Self(parents: parents, lineage: lineage, owners: owners, contents: contents, members: members, scopes: scopes, locators: locators)
    }

    static func buildContainers(
        snapshot: AccessibilitySnapshot, held: [AccessibilityElement.ID: AccessibilityElement], hierarchy: Self, recognizedLabels: [AccessibilityElement.ID: RecognizedText],
        heads: Set<AccessibilityElement.ID>, controls: ControlBuilder.Built
    ) -> [Container] {
        let truncated: Set<AccessibilityElement.ID> = Set(snapshot.truncated)
        let windowRows: [CGWindowID: InstanceState.Window] = Dictionary(snapshot.windows.map { row in (row.number, row) }) { first, _ in first }
        let popUpLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return hierarchy.scopes.map { element, kind, locator, ref in
            let inner: [AccessibilityElement] = hierarchy.members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let closed: Bool = kind == .menu && frame == nil
            let chain: [AccessibilityElement.ID] = Array(sequence(first: element.id) { scope in hierarchy.owners[scope] }.prefix(held.count))
            let owned: CGWindowID? = chain.firstNonNil { scope in held[scope]?.window }
            let menuRows: [InstanceState.Window] =
                frame.map { rect in snapshot.windows.filter { row in row.onScreen && row.layer >= popUpLevel && abs(row.frame.width - rect.width) <= 2 && abs(row.frame.height - rect.height) <= 2 } }
                ?? []
            let enclosing: InstanceState.Window? = menuRows.min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
            let window: CGWindowID? = kind == .menu ? enclosing?.number ?? owned : owned ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in windowRows[number] }
            let title: String? = element.label(recognized: recognizedLabels[element.id])?.text
            let modal: Bool = element.flag(.modal) == true
            let shownText: [String] = inner.filter { member in member.role == .staticText && member.worded && !controls.titles.contains(member.id) && !controls.taken.contains(member.id) }.compactMap {
                member in member.text(.value)
            }
            let cut: Bool = truncated.contains(element.id) || inner.contains { member in truncated.contains(member.id) }
            let edited: Bool? = element.values[.closeButton]?.element.flatMap { button in held[button]?.flag(.edited) }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap { attribute in
                element.values[attribute]?.element.flatMap { button in controls.refs[button] }
            }
            return Container(
                ref: ref, locator: locator, kind: kind, title: title, help: element.text(.help), document: element.text(.document).flatMap(URL.init(string:)), edited: edited,
                fullScreen: element.flag(.fullScreen), minimized: element.flag(.minimized) ?? row?.minimized, loaded: element.flag(.loaded), loadingProgress: element.values[.loadingProgress]?.number,
                window: window, frame: frame, layer: row?.layer, closed: closed, modal: modal, prompting: modal && (kind.isPrompting || frame != nil),
                focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil, parent: hierarchy.owners[element.id].flatMap { owner in controls.refs[owner] },
                default: element.values[.defaultButton]?.element.flatMap { button in controls.refs[button] },
                cancel: element.values[.cancelButton]?.element.flatMap { button in controls.refs[button] }, close: element.values[.closeButton]?.element.flatMap { button in controls.refs[button] },
                windowButtons: buttons.isEmpty ? nil : buttons, text: shownText, runs: snapshot.runs[element.id]?.map { run in run.referring(to: controls.refs, in: held) }, truncated: cut,
                opaque: heads.contains(element.id) && kind != .menu, controls: controls.byOwner[element.id] ?? [])
        }
    }
}
