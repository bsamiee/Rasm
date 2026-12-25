public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import Containers
public import CoreGraphics
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowIdentity: Equatable, Sendable {
    public let ownerPID: pid_t
    public let process: ProcessInstance?
    public let title: String?
    public let role: NSAccessibility.Role?
    public let subrole: NSAccessibility.Subrole?
    public let tabGroupID: String?
    public let documentURL: URL?
}

private struct WindowReads: Sendable {
    var attributes: [CGWindowID: AXUIElement.Attributes] = [:]
    var shown: [Set<CGWindowID>] = []
    var separate: Set<CGWindowID> = []
}

struct TabGroups<Element: Hashable & Sendable>: Sendable {
    enum Bar: Equatable, Sendable {
        case absent
        case shown(Element)
    }

    private var bars: (listed: Set<CGWindowID>, read: [CGWindowID: Bar]) = ([], [:])
    private var members: BoundedCache<Element, Set<CGWindowID>>

    init(capacity: Int) { members = BoundedCache(capacity: capacity) }

    func bars(of listed: Set<CGWindowID>) -> [CGWindowID: Bar] { bars.listed == listed ? bars.read : [:] }

    mutating func settle(_ read: [CGWindowID: Bar], of listed: Set<CGWindowID>) -> [Set<CGWindowID>] {
        bars = (listed, read)
        let showing: [Element: Set<CGWindowID>] = read.reduce(into: [:]) { groups, entry in
            switch entry.value {
            case .shown(let group): groups[group, default: []].insert(entry.key)
            case .absent: ()
            }
        }
        let left = members.removeAll { group, held in showing[group] != nil || !held.isDisjoint(with: read.keys) }.map { group, held in (group, held.subtracting(read.keys)) }
        let settled = Dictionary(uniqueKeysWithValues: left).merging(showing) { held, shown in held.union(shown) }.filter { _, held in !held.isEmpty }
        settled.forEach { group, held in members.insert(held, forKey: group) }
        return showing.keys.compactMap { group in settled[group] }
    }

    static func keys(of shown: [Set<CGWindowID>], apart separate: Set<CGWindowID>, in desired: Set<CGWindowID>, retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let shown = shown.map { group in group.intersection(desired) }.filter { group in !group.isEmpty }
        let placed: Set<CGWindowID> = shown.reduce(separate) { known, group in known.union(group) }
        let remembered: [(holders: [Set<CGWindowID>], free: Set<CGWindowID>)] = [String: [(key: CGWindowID, value: String)]](grouping: prior, by: \.value).values.map { entries in
            let members = Set(entries.map(\.key))
            return (shown.filter { group in !group.isDisjoint(with: members) }, members.subtracting(placed))
        }
        let joined = shown.map { group in remembered.reduce(group) { held, entry in entry.holders == [group] ? held.union(entry.free) : held } }
        let hidden = remembered.filter { entry in entry.holders.count != 1 && !entry.free.isEmpty }.map(\.free)
        let ordered: [[CGWindowID]] = (joined + hidden).map { members in members.sorted() }.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func identities(
        of windows: IdentifiedArrayOf<WindowRecord>, retaining previous: [CGWindowID: WindowIdentity] = [:]
    ) async -> (identities: [CGWindowID: WindowIdentity], failures: [pid_t: WindowServerError]) {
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
        let outcome: Result<WindowReads, WindowServerError> = await Result { () async throws(WindowServerError) -> WindowReads in
            let worker = try accessibility.worker(for: pid)
            return try await worker.perform { () throws(WindowServerError) -> WindowReads in
                let listed = try worker.visit(worker.application.windows()) { window in (window: AXElementHandle(window), id: window.drawingWindowID) }
                let windows: [CGWindowID: AXElementHandle] = Dictionary(listed.compactMap { window, id in id.map { id in (id, window) } }) { first, _ in first }
                let read = windows.filter { id, _ in desired.contains(id) }
                let attributes = try worker.visit(read.values.map(\.element)) { window in window.attributes([.role, .subrole, .document, .title]) }
                let (shown, separate) = try worker.tabGroups(of: read, among: Set(windows.keys))
                return WindowReads(attributes: Dictionary(uniqueKeysWithValues: zip(read.keys, attributes)), shown: shown, separate: separate)
            }
        }
        let reads = outcome[case: \.success] ?? WindowReads()
        let tabs = TabGroups<AXElementHandle>.keys(of: reads.shown, apart: reads.separate, in: desired, retaining: prior.compactMapValues(\.tabGroupID))
        let process: ProcessInstance? = owner[case: \.success]
        let identities: [(CGWindowID, WindowIdentity)] = desired.map { (id: CGWindowID) -> (CGWindowID, WindowIdentity) in
            let attributes: AXUIElement.Attributes? = reads.attributes[id]
            let values: [NSAccessibility.Attribute: AttributeValue<AXElementHandle>] = attributes?.values ?? [:]
            let document: URL? =
                switch attributes?.observations[.document] {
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
            return (id, WindowIdentity(ownerPID: pid, process: process, title: values[.title]?.text, role: values.role, subrole: values.subrole, tabGroupID: tabs[id], documentURL: document))
        }
        return (Dictionary(uniqueKeysWithValues: identities), outcome[case: \.failure])
    }
}

extension ProcessAXWorker {
    fileprivate func tabGroups(of windows: [CGWindowID: AXElementHandle], among listed: Set<CGWindowID>) throws(WindowServerError) -> (shown: [Set<CGWindowID>], separate: Set<CGWindowID>) {
        let known = tabBars(of: listed)
        let asked = windows.filter { id, _ in known[id] == nil }
        let bars = try visit(asked.values.map(\.element)) { window throws(WindowServerError) in try? tabBar(of: window) }
        let read = known.merging(zip(asked.keys, bars).compactMap { id, bar in bar.map { bar in (id, bar) } }) { _, read in read }
        try WindowServerError.checkCancellation()
        return (settleTabs(read, of: listed), Set(read.filter { _, bar in bar == .absent }.keys))
    }

    private func tabBar(of window: AXUIElement) throws(WindowServerError) -> TabGroups<AXElementHandle>.Bar? {
        let children = try visit(window.elements(.children)) { child in (element: child, role: child.role) }
        return switch children.first(where: { child in child.role == .tabGroup })?.element {
        case let group?: .shown(AXElementHandle(group))
        case nil: children.allSatisfy { child in child.role != nil } ? .absent : nil
        }
    }
}
