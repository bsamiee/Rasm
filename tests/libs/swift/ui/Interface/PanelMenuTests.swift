internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct PanelMenuTests {
    private let rows = [UUID(), UUID(), UUID()]

    @Test func aLeaveThatArrivesAfterTheNextEnterKeepsTheNextRowLit() {
        let menu = MenuTracking()
        menu.point(at: rows[0], isInside: true)
        menu.point(at: rows[1], isInside: true)
        menu.point(at: rows[0], isInside: false)
        #expect(menu.highlighted == rows[1])
        menu.point(at: rows[1], isInside: false)
        #expect(menu.highlighted == nil)
    }

    @Test(arguments: [(Int?.none, RovingDelta.down, 0), (nil, .up, 2), (0, .down, 1), (2, .down, 2), (1, .home, 0), (1, .end, 2)]) func theKeysGoOnFromTheRowUnderThePointer(
        pointed: Int?, key: RovingDelta, expected: Int
    ) {
        let menu = MenuTracking()
        menu.show(rows)
        pointed.map { menu.point(at: rows[$0], isInside: true) }
        #expect(menu.step(key))
        #expect(menu.highlighted == rows[expected])
    }

    @Test func aMenuWithoutCommandsLeavesTheKeysToOthers() {
        let menu = MenuTracking()
        #expect(!menu.step(.down))
        #expect(!menu.choose(menu.highlighted))
    }

    @Test func aRowDisabledUnderThePointerCannotBeChosen() {
        let menu = MenuTracking()
        menu.show(rows)
        menu.point(at: rows[1], isInside: true)
        menu.show([rows[0], rows[2]])
        #expect(!menu.choose(menu.highlighted))
        #expect(menu.chosen == nil)
    }

    @Test func aSecondClickWaitsUntilTheFirstCommandWasTaken() {
        let menu = MenuTracking()
        menu.choose(rows[0])
        menu.choose(rows[1])
        #expect(menu.chosen == rows[0])
        menu.finish()
        menu.choose(rows[1])
        #expect(menu.chosen == rows[1])
    }

    @Test func commandsAndOtherRowsShareOneColumnAndOneHeight() {
        var frames: [String: CGRect] = [:]
        func label(_ name: String) -> some View {
            Color.clear.frame(width: 40, height: 16).onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named("menu"))
            } action: { frame in
                frames[name] = frame
            }
        }
        let menu = Form {
            Section {
                label("text")
                Button {
                } label: {
                    label("command")
                }
                label("wide").rowInsets(.horizontal, 0)
            }
        }.formStyle(.menu).buttonStyle(.menuRow())
        let metrics = MenuMetrics(rowInsets: EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 14), rowHeight: 22, highlightInset: 6, edgeSpacing: 6)
        let host = Offscreen().host(menu.theme { $0.menu = metrics }.frame(width: 240).coordinateSpace(.named("menu")))
        withExtendedLifetime(host) {
            expectNoDifference(frames.mapValues(\.origin), ["text": CGPoint(x: 14, y: 9), "command": CGPoint(x: 14, y: 31), "wide": CGPoint(x: 0, y: 53)])
            expectNoDifference(host.bounds.height, 78)
        }
    }
}
