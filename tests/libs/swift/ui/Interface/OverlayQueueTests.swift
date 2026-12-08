import Foundation
import OrderedCollections
import SwiftUI
import Testing

@testable import Interface

// --- [MODELS] --------------------------------------------------------------------------

@MainActor private final class OverlaySource {
    var isBound = true
    var builds = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor @Test
func withdrawnOverlaySkipsItsBuilderAndAdmitsTheNextRequest() {
    let controller = OverlayController()
    controller.attach(UUID(), active: true)
    let first = controller.present { Text("First") }

    let source = OverlaySource()
    let withdrawn = controller.present(
        .init(),
        replacement: nil,
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
        content: {
            source.builds += 1
            return Text("Withdrawn")
        },
    )
    let next = controller.present { Text("Next") }
    let withdrawalWasQueued = withdrawn.state == .queued
    let nextWasQueued = next.state == .queued
    #expect(withdrawalWasQueued)
    #expect(nextWasQueued)

    source.isBound = false
    first.dismiss()

    let withdrawalFinished = withdrawn.state == .finished(.dismissed)
    let nextWasAdmitted = next.state == .presenting
    let skippedWithdrawnBuilder = source.builds == 0
    #expect(withdrawalFinished)
    #expect(nextWasAdmitted)
    #expect(skippedWithdrawnBuilder)
}

@MainActor @Test
func withdrawnReplacementKeepsTheDisplayedOverlay() throws {
    let controller = OverlayController()
    let mount = UUID()
    controller.attach(mount, active: true)
    let first = controller.present(.init(interaction: .modal())) { Text("First") }
    let firstEntry = try #require(controller.slots.values.first?.last)
    controller.install(firstEntry, mount: mount)
    controller.didPresent(firstEntry, mount: mount)

    let source = OverlaySource()
    let replacement = controller.present(
        .init(),
        replacement: .preferred(first),
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
        content: { Text("Replacement") },
    )
    let replacementEntry = try #require(controller.slots.values.first?.last)
    try #require(controller.prepare(replacementEntry, mount: mount))

    source.isBound = false
    controller.install(replacementEntry, mount: mount)

    let firstRemainsPresented = first.state == .presented
    let replacementWasDismissed = replacement.state == .finished(.dismissed)
    let firstOwnsBackdrop = controller.backdrop.owner?.id == first.id
    #expect(firstRemainsPresented)
    #expect(replacementWasDismissed)
    #expect(firstOwnsBackdrop)
}
