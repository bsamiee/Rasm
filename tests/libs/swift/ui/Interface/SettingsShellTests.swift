internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Catalog {
    var sections: [[IndexPath]] = []
    var visible: [UUID: IndexPath] = [:]
    var width: CGFloat?
}

private struct Pane: View {
    let pane: IndexPath
    let catalog: Catalog

    @Environment(\.navigationPage) private var navigation
    @State private var mount = UUID()

    var body: some View {
        let current = navigation?.isCurrent != false ? pane : nil
        Text(verbatim: "\(pane.section).\(pane.item)").onAppear { catalog.visible[mount] = current }.onChange(of: current) { _, current in catalog.visible[mount] = current }.onDisappear {
            catalog.visible[mount] = nil
        }
    }
}

private struct Shell: View {
    let catalog: Catalog

    var body: some View {
        let selection = catalog.sections.last { !$0.isEmpty }?.last
        SettingsShell(selection: selection.map(Binding<IndexPath>.constant), isSearchable: false) {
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
                let expected = Set(panes.suffix(1))
                window.setContentSize(size)
                window.layoutIfNeeded()
                try #require(await Observations { catalog.width == size.width && Set(catalog.visible.values) == expected }.contains(true))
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
