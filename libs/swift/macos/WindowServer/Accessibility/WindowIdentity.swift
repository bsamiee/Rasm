public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowIdentity: Equatable, Sendable {
    public let ownerPID: pid_t
    public let process: ProcessInstance?
    public let title: String?
    public let role: NSAccessibility.Role?
    public let subrole: NSAccessibility.Subrole?
    public let tabGroupID: String?
    public let documentURL: URL?

    package init(ownerPID: pid_t, process: ProcessInstance?, title: String?, role: NSAccessibility.Role?, subrole: NSAccessibility.Subrole?, tabGroupID: String?, documentURL: URL?) {
        (self.ownerPID, self.process, self.title, self.role, self.subrole, self.tabGroupID, self.documentURL) = (ownerPID, process, title, role, subrole, tabGroupID, documentURL)
    }
}

@CasePathable @dynamicMemberLookup private enum TabMembership: Sendable {
    case separate
    case complete(Set<CGWindowID>)
    case linked(Set<CGWindowID>)
    case identified(String)
}

private struct WindowRead: Sendable {
    let attributes: AXAttributeBatch
    let tabs: TabMembership?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func identities(of windows: [WindowRecord], retaining previous: [CGWindowID: WindowIdentity] = [:]) async -> (identities: [CGWindowID: WindowIdentity], failures: [pid_t: WindowServerError])
    {
        let owners: [CGWindowID: pid_t] = Dictionary(windows.map { window in (window.id, window.ownerPID) }) { _, last in last }
        let retained: [CGWindowID: WindowIdentity] = previous.filter { id, known in owners[id].map { owner in owner == known.ownerPID } ?? true }
        let batches: [(pid_t, [CGWindowID: WindowIdentity], WindowServerError?)] = await Dictionary(grouping: windows, by: \.ownerPID).concurrentMap { [self] entry in
            let (pid, owned) = (entry.key, entry.value)
            let (identities, failure) = await identities(in: Set(owned.map(\.id)), owner: pid, retaining: retained.filter { _, known in known.ownerPID == pid })
            return (pid, identities, failure)
        }
        return (
            batches.reduce(into: [:]) { settled, batch in settled.merge(batch.1) { first, _ in first } },
            Dictionary(uniqueKeysWithValues: batches.compactMap { pid, _, failure in failure.map { failure in (pid, failure) } })
        )
    }

    private func identities(
        in observed: Set<CGWindowID>, owner pid: pid_t, retaining previous: [CGWindowID: WindowIdentity]
    ) async -> (identities: [CGWindowID: WindowIdentity], failure: WindowServerError?) {
        let owner = Result { () throws(Errno) in try ProcessInstance(of: pid) }
        let prior: [CGWindowID: WindowIdentity] = previous.filter { _, window in
            switch (owner, window.process) {
            case (.failure(.noSuchProcess), _): false
            case (.success(let live), let known?): live == known
            case (.failure, let known?): !known.hasExited
            case (_, nil): true
            }
        }
        let desired: Set<CGWindowID> = observed.union(prior.keys)
        let outcome: Result<[CGWindowID: WindowRead], WindowServerError> = await Result { () async throws(WindowServerError) -> [CGWindowID: WindowRead] in
            let worker = try workers.worker(for: pid)
            return try await worker.perform { () throws(WindowServerError) -> [CGWindowID: WindowRead] in
                let listed = worker.application.elements(.windows)
                let opened: [AXUIElement] = (try listed.answer.answered(listed.elements, process: pid) ?? []).map(worker.timed)
                let rows: [(CGWindowID, WindowRead)] = opened.compactMap { (window: AXUIElement) -> (CGWindowID, WindowRead)? in
                    switch window.drawingWindowID {
                    case let id? where desired.contains(id): (id, WindowRead(attributes: window.attributeBatch([.role, .subrole, .document, .title]), tabs: worker.tabMembership(of: window, id: id)))
                    case .some, nil: nil
                    }
                }
                return Dictionary(rows) { first, _ in first }
            }
        }
        let reads: [CGWindowID: WindowRead] = outcome[case: \.success] ?? [:]
        let tabs: [CGWindowID: String] = reads.compactMapValues(\.tabs).groups(in: desired, retaining: prior.compactMapValues(\.tabGroupID))
        let process: ProcessInstance? = owner[case: \.success]
        let identities: [(CGWindowID, WindowIdentity)] = desired.map { (id: CGWindowID) -> (CGWindowID, WindowIdentity) in
            let attributes: AXAttributeBatch? = reads[id]?.attributes
            let values: [NSAccessibility.Attribute: AttributeValue] = attributes?.values ?? [:]
            let document: URL? =
                switch attributes?.slots.first(where: { slot in slot.attribute == .document })?.observation {
                case .value(.url(value: let url)): url
                case .value(let value):
                    value.text.flatMap { (text: String) -> URL? in
                        switch (text.hasPrefix("/"), URL(string: text)) {
                        case (true, _): URL(filePath: text)
                        case (false, let url?) where url.scheme != nil: url
                        case (false, _): nil
                        }
                    }
                case .refused(.noValue), .refused(.attributeUnsupported): nil
                default: prior[id]?.documentURL
                }
            return (
                id,
                WindowIdentity(
                    ownerPID: pid, process: process, title: values[.title]?.text, role: values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)),
                    subrole: values[.subrole]?.text.map(NSAccessibility.Subrole.init(rawValue:)), tabGroupID: tabs[id], documentURL: document)
            )
        }
        return (Dictionary(uniqueKeysWithValues: identities), outcome[case: \.failure])
    }
}

extension ProcessAXWorker {
    fileprivate func tabMembership(of window: AXUIElement, id: CGWindowID) -> TabMembership? {
        let (answer, listed) = window.elements(.children)
        let roled: [(element: AXUIElement, role: NSAccessibility.Role)] = (listed ?? []).map(timed).compactMap { child in child.role.map { role in (child, role) } }
        switch (answer, listed.map(\.count), roled.first { entry in entry.role == .tabGroup }?.element) {
        case (.noValue, _, _), (.attributeUnsupported, _, _): return .separate
        case (.success, _?, let group?):
            let tabs: [AXUIElement] = (group.elements(.tabs).elements ?? []).map(timed)
            let windows: Set<CGWindowID> = Set(
                tabs.compactMap { (tab: AXUIElement) -> CGWindowID? in
                    let linked: [AXUIElement] = tab.elements(.linkedUIElements).elements ?? []
                    let window = linked.lazy.map { element in self.timed(element) }.first { child in child.role == .window }
                    return window?.drawingWindowID ?? tab.drawingWindowID
                })
            let members: Set<CGWindowID> = windows.union([id])
            return switch (windows.count == tabs.count && windows.contains(id), members.count > 1) {
            case (true, _): .complete(windows)
            case (false, true): .linked(members)
            case (false, false): group.value(.identifier).value?.text.flatMap { identifier in identifier.isEmpty ? nil : TabMembership.identified(identifier) }
            }
        case (.success, .some(roled.count), nil): return .separate
        case (_, _, _): return nil
        }
    }
}

extension [CGWindowID: TabMembership] {
    fileprivate func groups(in desired: Set<CGWindowID>, retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let separate: Set<CGWindowID> = Set(filter { _, fact in fact.is(\.separate) }.keys)
        let scoped: (Set<CGWindowID>) -> Set<CGWindowID> = { members in members.intersection(desired).subtracting(separate) }
        let confirmed: Set<Set<CGWindowID>> = Set(values.compactMap(\.complete).map(scoped).filter { members in !members.isEmpty })
        let maximal: Set<Set<CGWindowID>> = confirmed.filter { members in !confirmed.contains { other in members.isStrictSubset(of: other) } }
        let exact: Set<Set<CGWindowID>> = maximal.filter { members in !maximal.contains { other in members != other && !members.isDisjoint(with: other) } }
        let linked: [Set<CGWindowID>] = values.compactMap(\.linked).map(scoped).filter { members in !members.isEmpty }.connectedComponents()
        let anchors: [Set<CGWindowID>] = exact.map { (members: Set<CGWindowID>) -> Set<CGWindowID> in
            linked.filter { related in !related.isDisjoint(with: members) && exact.count { other in !related.isDisjoint(with: other) } == 1 }.reduce(members) { joined, related in joined.union(related)
            }
        }
        let covered: Set<CGWindowID> = anchors.reduce(separate) { known, members in known.union(members) }
        let identified: [Set<CGWindowID>] = [String: [(key: CGWindowID, value: String)]](grouping: compactMapValues(\.identified), by: \.value).values.map { entries in Set(entries.map(\.key)) }
        let remembered: [Set<CGWindowID>] = [String: [(key: CGWindowID, value: String)]](grouping: prior, by: \.value).values.map { entries in Set(entries.map(\.key)) }
        let unresolved: [Set<CGWindowID>] = (linked + identified + remembered).map { members in members.subtracting(covered) }.filter { members in !members.isEmpty }.connectedComponents()
        let ordered: [[CGWindowID]] = (anchors + unresolved).map { members in members.sorted() }.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in
            lhs.count == rhs.count ? lhs.lexicographicallyPrecedes(rhs) : lhs.count > rhs.count
        }
        return ordered.reduce(into: (used: Set<String>(), keys: [CGWindowID: String]())) { settled, members in
            let claimable: [String] = members.compactMap { window in prior[window] }.filter { key in !settled.used.contains(key) }
            let counts: [String: Int] = [String: [String]](grouping: claimable, by: \.self).mapValues(\.count)
            let fresh: String = members.map { window in "\(window)" }.joined(separator: "-")
            let key: String =
                counts.min { lhs, rhs in (rhs.value, lhs.key) < (lhs.value, rhs.key) }?.key ?? sequence(first: fresh) { key in key + "'" }.first { key in !settled.used.contains(key) } ?? fresh
            settled.used.insert(key)
            settled.keys.merge(members.map { window in (window, key) }) { _, assigned in assigned }
        }.keys
    }
}

extension Sequence {
    fileprivate func connectedComponents<Member: Hashable>() -> [Set<Member>] where Element == Set<Member> {
        reduce(into: []) { groups, members in
            let meeting = groups.filter { group in !group.isDisjoint(with: members) }
            groups.removeAll { group in !group.isDisjoint(with: members) }
            groups.append(meeting.reduce(members) { joined, group in joined.union(group) })
        }
    }
}
