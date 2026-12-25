internal import AppKit
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Catalog { var sections: [Int] = [] }

private struct Shell: View {
    let catalog: Catalog

    var body: some View {
        SettingsShell(isSearchable: false) {
            ForEach(Array(catalog.sections.enumerated()), id: \.offset) { index, panes in
                Section("\(index)") { ForEach(0..<panes, id: \.self) { pane in Text(verbatim: "\(index).\(pane)").settingsPane("\(index).\(pane)", systemImage: "gear", id: "\(index).\(pane)") } }
            }
        }
    }
}

@MainActor private func table(in root: NSView) -> NSTableView? {
    sequence(state: [root]) { pending -> NSView? in
        pending.popLast().map { view in
            pending += view.subviews
            return view
        }
    }.lazy.compactMap { $0 as? NSTableView }.first
}

@MainActor private func rowsAfterEachChange(of sections: [[Int]]) -> [Int] {
    let catalog = Catalog()
    let host = Offscreen().host(Shell(catalog: catalog), size: CGSize(width: 720, height: 240))
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    return sections.enumerated().map { step, panes in
        catalog.sections = panes
        window.setContentSize(CGSize(width: step.isMultiple(of: 2) ? 720 : 560, height: 240))
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let table = table(in: host)
        table?.scrollRowToVisible(max(0, (table?.numberOfRows ?? 0) - 1))
        window.layoutIfNeeded()
        return table?.numberOfRows ?? 0
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SettingsShellTests {
    @Test(.timeLimit(.minutes(1))) func theSidebarSurvivesSectionsThatComeAndGo() async {
        await #expect(processExitsWith: .success) {
            let changes = [[3, 2, 4], [3, 4], [3], [], [1], [6, 6, 6], [6, 6], [2, 6], [0, 1], [3, 2, 4]]
            let rows = await rowsAfterEachChange(of: changes + changes.reversed() + changes)
            #expect(zip(changes, rows).filter { sections, rows in rows < sections.reduce(0, +) }.map(\.0) == [])
        }
    }
}
