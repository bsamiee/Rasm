internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialTrackerTests {
    private static let metrics = RadialMenuStyle.Metrics(slotRadius: 85, center: 24)

    private let items: [RadialItem<String>?] = [RadialItem("up"), RadialItem("submenu", children: [RadialItem("first"), RadialItem("second")], reach: 170), nil, RadialItem("left", isEnabled: false)]

    private func tracker(_ targeting: RadialMenuStyle.Targeting = .nearest(), isLatched: Bool = false) -> RadialMenuSession<String>.Tracking {
        RadialMenuSession<String>.Tracking(items, style: .init(metrics: Self.metrics, targeting: targeting), isLatched: isLatched)
    }

    // --- [PLACE]

    @Test func anEmptySlotKeepsItsPlaceOnTheRing() {
        expectNoDifference(tracker().roots.map(\.id), ["up", "submenu", "left"])
        expectNoDifference(tracker().roots.map(\.angle), [0, 90, 270])
        expectNoDifference(tracker().roots.map { root in (root.center.x.rounded(), root.center.y.rounded()) }.map { x, y in [x, y] }, [[0, -85], [85, 0], [-85, 0]])
    }

    @Test func theSlotsOfASubmenuStandOneRingFurtherOutAroundIt() throws {
        let submenu = try #require(tracker().roots.first { root in root.hasSubmenu })
        let children = submenu.children
        expectNoDifference(children.map(\.id), ["first", "second"])
        #expect(children.allSatisfy { child in child.band.lowerBound == submenu.band.upperBound })
        expectNoDifference(((children[0].angle + children[1].angle) / 2).rounded(), submenu.angle)
        #expect(children[0].angle < submenu.angle)
    }

    // --- [CHOICE]

    @Test(arguments: [(CGVector(dx: 0, dy: -80), ["up"]), (CGVector(dx: 80, dy: 0), ["submenu"]), (CGVector(dx: -80, dy: 0), ["up"]), (CGVector(dx: 5, dy: 0), [])] as [(CGVector, [String])])
    func theNearestOfferedSlotIsChosenOnceThePointerLeavesTheCenter(movement: CGVector, path: [String]) { expectNoDifference(tracker().moving(by: movement).path, path) }

    @Test func anUnassignedDirectionDoesNotRunItsNeighborOnRelease() {
        var menu = tracker().moving(by: CGVector(dx: 0, dy: 85))
        #expect(menu.selected == nil)
        expectNoDifference(menu.release(), .cancelled)
    }

    @Test func aSubmenuRecedesWhenThePointerReturnsToItsParent() throws {
        let opened = tracker().moving(by: CGVector(dx: 85, dy: 0))
        let child = try #require(opened.selecting("first"))
        let parent = try #require(opened.selected)
        expectNoDifference(child.pointing(at: parent.center).path, ["submenu"])
    }

    @Test func aSubmenuOpensUnderThePointerAndYieldsItsSlots() throws {
        let opened = tracker().moving(by: CGVector(dx: 80, dy: 0))
        expectNoDifference(opened.sectors.map(\.id), ["up", "submenu", "left", "first", "second"])
        let first = try #require(opened.sectors.first { sector in sector.id == "first" })
        let reached = opened.moving(by: CGVector(dx: first.center.x - 80, dy: first.center.y))
        expectNoDifference(reached.path, ["submenu", "first"])
        expectNoDifference(reached.selected?.id, "first")
    }

    @Test func aSlotTurnedOffIsNeitherSteppedToNorSelected() {
        let start = tracker().moving(by: CGVector(dx: 0, dy: -80))
        expectNoDifference([start.stepping(1), start.stepping(-1)].map(\.path), [["submenu"], ["submenu"]])
        #expect(start.selecting("left") == nil)
        expectNoDifference(start.selecting("submenu")?.path, ["submenu"])
    }

    @Test func aLatchedMenuFollowsThePlaceOfThePointer() {
        let latched = tracker(isLatched: true)
        expectNoDifference(latched.moving(to: CGPoint(x: 0, y: -80)).moving(to: CGPoint(x: 80, y: 0)).path, ["submenu"])
    }

    @Test func aNestedSubmenuUsesTheSameCentersForPointingAndActivation() throws {
        let branch = RadialItem("branch", children: [RadialItem("leaf")])
        let root = RadialItem("root", children: [branch])
        let opened = RadialMenuSession<String>.Tracking([root, nil, nil, nil], style: .init(metrics: Self.metrics))
        let parent = try #require(opened.selecting("root"))
        let child = try #require(parent.selecting("branch"))
        let leaf = try #require(child.sectors.first { $0.id == "leaf" })
        var pointed = child.pointing(at: leaf.center)
        expectNoDifference(pointed.path, ["root", "branch", "leaf"])
        expectNoDifference(pointed.release(), .selected("leaf"))
    }

    @Test func anEmptySubmenuAndAmbiguousIdentifiersCannotRun() {
        let items = [RadialItem("empty", children: []), RadialItem("same"), RadialItem("same")]
        let menu = RadialMenuSession<String>.Tracking(items)
        #expect(menu.selecting("empty") == nil)
        #expect(menu.selecting("same") == nil)
        #expect(menu.stepping(1).selected == nil)
    }

    @Test func aClickBeyondTheOutermostLevelCancelsEvenWhenPointingAtAnItem() {
        var menu = tracker(isLatched: true)
        expectNoDifference(menu.click(at: CGPoint(x: 0, y: -300)), .cancelled)
    }

    @Test func aClickCannotExpandTheTargetPastTheVisibleMenu() {
        var menu = tracker(isLatched: true)
        expectNoDifference(menu.click(at: CGPoint(x: 180, y: 0)), .cancelled)
    }

    @Test func aDisabledSlotNeverAcceptsThePreviousSelection() throws {
        var menu = try #require(tracker().selecting("up"))
        expectNoDifference(menu.receive(.activate("left")), .pending)
        expectNoDifference(menu.selected?.id, "up")
    }

    @Test func editingAnInheritedSubmenuPreservesTheOtherSlotsAndScopes() throws {
        let first = RadialMenuSlot(content: Entry.command("First"))
        let second = RadialMenuSlot(content: Entry.command("Second"))
        var slots = RadialMenuSlots<Entry, String>([.submenu([first, second]), .empty])
        let parent = try #require(slots.slots.first?.id)
        slots[slot: first.id, in: "A"] = .command("One")
        slots[slot: second.id, in: "A"] = .command("Two")
        expectNoDifference(slots[slot: first.id, in: "A"], .command("One"))
        expectNoDifference(slots[slot: second.id, in: "B"], .command("Second"))
        slots[slot: parent, in: "A"] = nil
        expectNoDifference(slots[slot: first.id, in: "A"], .command("First"))
        #expect(slots.overrides.isEmpty)
    }

    private enum Entry: RadialMenuEntry {
        case empty
        case command(String)
        case submenu([RadialMenuSlot<Self>])

        var children: [RadialMenuSlot<Self>]? {
            get {
                switch self {
                case .submenu(let entries): entries
                case .command, .empty: nil
                }
            }
            set { self = newValue.map(Self.submenu) ?? self }
        }
    }
}
