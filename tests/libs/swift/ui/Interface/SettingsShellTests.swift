internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Foundation
internal import Interface
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Catalog {
    var sections: [[IndexPath]] = []
    var mounted: [UUID: IndexPath] = [:]
    var width: CGFloat?

    var lastPane: IndexPath? { sections.last { !$0.isEmpty }?.last }

    var showsSelection: Bool { lastPane.map { mounted.values.contains($0) } ?? mounted.isEmpty }
}

private struct Pane: View {
    let pane: IndexPath
    let catalog: Catalog

    @State private var mount = UUID()

    var body: some View { Text(verbatim: "\(pane.section).\(pane.item)").onChange(of: pane, initial: true) { catalog.mounted[mount] = pane }.onDisappear { catalog.mounted[mount] = nil } }
}

private struct Shell: View {
    let catalog: Catalog

    var body: some View {
        SettingsShell(selection: catalog.lastPane.map(Binding<IndexPath>.constant), isSearchable: false) {
            ForEach(catalog.sections.enumerated(), id: \.offset) { index, panes in
                Section("\(index)") { ForEach(panes, id: \.self) { pane in Pane(pane: pane, catalog: catalog).settingsPane("\(index).\(pane.item)", systemImage: "gear", id: pane) } }
            }
        }.onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            catalog.width = width
        }
    }
}

@MainActor private func table(in root: NSView) -> NSTableView? { root as? NSTableView ?? root.subviews.reversed().firstNonNil { table(in: $0) } }

@MainActor private func resizeSidebar(through changes: [[Int]]) async throws {
    let catalog = Catalog()
    let watchdog = Watchdog(limit: .seconds(30))
    let sizes = [720, 560].map { CGSize(width: $0, height: 240) }
    try await Offscreen().withWindow(Shell(catalog: catalog), size: sizes[1], style: [.titled, .resizable]) { window in
        let host = try #require(window.contentView)
        try await zip(changes, sizes.cycled()).enumerated().async.forEach { step, change in
            let (counts, size) = change
            let mutation = "Step \(step), \(counts) at \(size.width)"
            try await watchdog.run(mutation) {
                catalog.sections = counts.enumerated().map { section, count in (0..<count).map { IndexPath(item: $0, section: section) } }
                let panes = catalog.sections.joined()
                window.setContentSize(size)
                window.layoutIfNeeded()
                let rendered = Observations { catalog.width == size.width && catalog.showsSelection }
                let ready = await Task.withDeadline(in: .seconds(5)) { await rendered.contains(true) }
                try #require(ready == true, "\(mutation) mounted \(catalog.mounted.values) at \(String(describing: catalog.width))")
                window.layoutIfNeeded()
                let sidebar = table(in: host)
                let rows = sidebar?.numberOfRows ?? 0
                let headers = counts.count(where: { $0 > 0 })
                try #require((panes.count...panes.count + headers).contains(rows), Comment(rawValue: mutation))
                (0..<rows).suffix(1).forEach { sidebar?.scrollRowToVisible($0) }
                window.layoutIfNeeded()
            }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SettingsShellTests {
    @Test(.timeLimit(.minutes(1))) func theSidebarSurvivesSectionsThatComeAndGo() async {
        await #expect(processExitsWith: .success) {
            let changes = [[3, 2, 4], [3, 4], [3], [], [1], [6, 6, 6], [6, 6], [2, 6], [0, 1], [3, 2, 4]]
            try await resizeSidebar(through: changes + changes.reversed() + changes)
        }
    }
}
