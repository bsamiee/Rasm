import Foundation
import OrderedCollections
import SwiftUI
import Testing

@testable import Overlays

// --- [MODELS] --------------------------------------------------------------------------

@MainActor
private final class OverlaySource {
    var isBound = true
    var builds = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor @Test
func withdrawnOverlaySkipsItsBuilderAndAdmitsNextRequest() {
    let controller = OverlayController(defaultQueue: .oneByOne)
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let first = controller.present(OverlayDescriptor(lane: .popover)) { Text("First") }

    let source = OverlaySource()
    let withdrawn = controller.submit(
        OverlayDescriptor<Void>(lane: .popover),
        replacement: nil,
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
    ) { _ in
        source.builds += 1
        return Text("Withdrawn")
    }
    let next = controller.present(OverlayDescriptor(lane: .popover)) { Text("Next") }

    #expect(withdrawn.state == .queued)
    #expect(next.state == .queued)

    source.isBound = false
    first.dismiss()

    #expect(withdrawn.state == .finished(.withdrawn))
    #expect(next.state == .presenting)
    #expect(source.builds == 0)
}

@MainActor @Test
func withdrawnReplacementKeepsDisplayedOverlay() throws {
    let controller = OverlayController(defaultQueue: .oneByOne)
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let first = controller.present(OverlayDescriptor(lane: .dialog, interaction: .modal())) { Text("First") }
    let firstEntry = try #require(controller.entry(for: first.id))
    controller.install(firstEntry, mountID: mountID)
    controller.didPresent(firstEntry, mountID: mountID)

    let source = OverlaySource()
    let replacement = controller.submit(
        OverlayDescriptor<Void>(lane: .dialog, interaction: .modal()),
        replacement: .preferred(first.id),
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
    ) { _ in Text("Replacement") }

    let replacementEntry = try #require(controller.entry(for: replacement.id))
    try #require(controller.prepare(replacementEntry, mountID: mountID))

    source.isBound = false
    controller.install(replacementEntry, mountID: mountID)

    #expect(first.state == .presented)
    #expect(replacement.state == .finished(.withdrawn))
    #expect(controller.backdropState.owner?.id == first.id)
}

@MainActor @Test
func oneByOneWaitFinishHoldsNextUntilRemovalCompletes() throws {
    let controller = OverlayController(defaultQueue: .oneByOneWaitFinish)
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let first = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("First") }
    let firstEntry = try #require(controller.entry(for: first.id))
    controller.install(firstEntry, mountID: mountID)
    controller.didPresent(firstEntry, mountID: mountID)

    let second = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("Second") }
    #expect(second.state == .queued)

    first.dismiss()
    #expect(first.state == .dismissing(.dismissed))
    #expect(second.state == .queued)

    controller.didRemove(firstEntry, mountID: mountID)
    #expect(first.state == .finished(.dismissed))
    #expect(second.state == .presenting)
}

@MainActor @Test
func requiredReplacementFailsWhenTargetIsAbsent() {
    let controller = OverlayController()
    controller.attach(UUID(), active: true)

    let missing = OverlayController().present { Text("Foreign") }
    let rejected = controller.present(OverlayDescriptor(lane: .toast), replacing: missing) { Text("Replaced") }

    #expect(rejected.state == .finished(.replacementUnavailable))
}
