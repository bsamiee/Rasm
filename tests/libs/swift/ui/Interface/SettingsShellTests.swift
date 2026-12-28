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
    var visible: Set<IndexPath> = []
    var width: CGFloat?
}

private struct Shell: View {
    let catalog: Catalog

    var body: some View {
        let selection = catalog.sections.last { !$0.isEmpty }?.last
        SettingsShell(selection: selection.map(Binding<IndexPath>.constant), isSearchable: false) {
            ForEach(catalog.sections.enumerated(), id: \.offset) { index, panes in
                Section("\(index)") {
                    ForEach(panes, id: \.self) { pane in
                        Text(verbatim: "\(index).\(pane.item)").onAppear { catalog.visible.insert(pane) }.onDisappear { catalog.visible.remove(pane) }.settingsPane(
                            "\(index).\(pane.item)", systemImage: "gear", id: pane)
                    }
                }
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
    let sizes = [720, 560].map { CGSize(width: $0, height: 240) }
    try await Offscreen().withWindow(Shell(catalog: catalog), size: sizes[1], style: [.titled, .resizable]) { window in
        let host = try #require(window.contentView)
        try await zip(changes, sizes.cycled()).async.forEach { counts, size in
            catalog.sections = counts.enumerated().map { section, count in (0..<count).map { IndexPath(item: $0, section: section) } }
            let panes = catalog.sections.joined()
            let expected = Set(panes.suffix(1))
            window.setContentSize(size)
            window.layoutIfNeeded()
            try #require(await Observations { catalog.width == size.width && catalog.visible == expected }.contains(true))
            window.layoutIfNeeded()
            let sidebar = table(in: host)
            let rows = sidebar?.numberOfRows ?? 0
            let headers = counts.count(where: { $0 > 0 })
            try #require((panes.count...panes.count + headers).contains(rows), "\(counts) at \(size.width)")
            (0..<rows).suffix(1).forEach { sidebar?.scrollRowToVisible($0) }
            window.layoutIfNeeded()
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SettingsShellTests {
    @Test(.timeLimit(.minutes(1))) func theSidebarSurvivesSectionsThatComeAndGo() async {
        await #expect(processExitsWith: .success) {
            let changes = [[3, 2, 4], [3, 4], [3], [], [1], [6, 6, 6], [6, 6], [2, 6], [0, 1], [3, 2, 4]]
            try await Watchdog(limit: .seconds(30)).run { try await resizeSidebar(through: changes + changes.reversed() + changes) }
        }
    }
}
