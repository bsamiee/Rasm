internal import Benchmark
internal import BenchmarkSupport
internal import Foundation
internal import Motion
internal import Overlays

// --- [MODELS] --------------------------------------------------------------------------

private struct OverlayScenarioFixture: Sendable {
    let mountID: UUID
    let requests: [OverlayRequestState]
    let leaseIDs: [UUID]
    let idleProbes: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeOverlayScenario(for regime: Regime) -> OverlayScenarioFixture {
    let (overlayCount, laneSlice, idleProbes): (Int, Int, Int) =
        switch regime {
            case .easy: (16, 1, 64)
            case .hard: (256, 6, 512)
        }
    let lanes: [OverlayLane] = [.toast, .banner, .popover, .hud, .dialog, .floatingPanel]
    let mountID = UUID(uuid: (0x10, 0x20, 0x30, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    let requests: [OverlayRequestState] = (0..<overlayCount).map { index in
        let lane = lanes[index % laneSlice]
        let defaults = lane.defaults
        let id = UUID(uuid: (0xAA, 0xBB, UInt8((index >> 8) & 0xFF), UInt8(index & 0xFF), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        let debounceKey: String? = index.isMultiple(of: 7) ? "group-\(index % 4)" : nil
        return OverlayRequestState(
            id: id,
            lane: lane,
            band: defaults.band,
            backend: defaults.backend,
            placement: defaults.placement,
            priority: (index * 7) % 11,
            queue: defaults.queue,
            interaction: defaults.interaction,
            debounceKey: debounceKey,
            debounce: debounceKey == nil ? .zero : .milliseconds(40),
            timeout: index.isMultiple(of: 3) ? .seconds(2) : nil,
            requiresTwoStageEscape: index.isMultiple(of: 5),
            hasCloseVeto: index.isMultiple(of: 9),
        )
    }
    let leaseIDs: [UUID] = (0..<laneSlice).map { index in
        UUID(uuid: (0xCC, 0xDD, 0, UInt8(index), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))
    }
    return OverlayScenarioFixture(mountID: mountID, requests: requests, leaseIDs: leaseIDs, idleProbes: idleProbes)
}

// --- [WORKLOADS]

private func requestEvents(
    for request: OverlayRequestState,
    index: Int,
    mountID: UUID,
    leaseID: UUID?,
    now: OverlayInstant,
) -> [OverlayEvent] {
    let base: [OverlayEvent] = [.submit(request, now: now)]
    let install: [OverlayEvent] = request.backend == .inWindow ? [.install(id: request.id, mountID: mountID, now: now)] : []
    let present: [OverlayEvent] = [.didPresent(id: request.id, mountID: mountID, now: now)]
    let hover: [OverlayEvent] =
        index.isMultiple(of: 4)
        ? [.hoverChanged(id: request.id, isHovered: true, mountID: mountID, now: now), .hoverChanged(id: request.id, isHovered: false, mountID: mountID, now: now)]
        : []
    let lease: [OverlayEvent] =
        switch (index.isMultiple(of: 8), leaseID) {
            case (true, .some(let id)):
                [.acquireLease(id: id, lane: request.lane, priority: 5, now: now), .releaseLease(id: id, now: now)]
            default:
                []
        }
    let escape: [OverlayEvent] = index.isMultiple(of: 5) ? [.escapePressed(mountID: mountID, now: now)] : []
    let dismiss: [OverlayEvent] = [.requestDismiss(id: request.id, reason: .programmatic, disablesAnimations: false, now: now)]
    let veto: [OverlayEvent] = request.hasCloseVeto ? [.closeVetoResolved(id: request.id, reason: .programmatic, decision: .allow, now: now)] : []
    let remove: [OverlayEvent] = [.didRemove(id: request.id, mountID: mountID, now: now)]
    return base + install + present + hover + lease + escape + dismiss + veto + remove
}

private func isScheduledWakeup(_ effect: OverlayEffect) -> Bool {
    switch effect {
        case .scheduleWakeup(let deadline): deadline != nil
        default: false
    }
}

private func measureOverlayReducerArbitration(_ fixture: OverlayScenarioFixture) -> Digest {
    var state = OverlayReducerState()
    var now = OverlayInstant()
    let attachCount = OverlayReducer.reduce(
        &state,
        event: .attach(mountID: fixture.mountID, isActive: true, clickThrough: false, now: now),
    ).count

    let lifecycleEffects: Int = fixture.requests.enumerated().reduce(attachCount) { total, entry in
        now = now.advanced(by: .milliseconds(16))
        let events = requestEvents(for: entry.element, index: entry.offset, mountID: fixture.mountID, leaseID: fixture.leaseIDs.first, now: now)
        let produced = events.reduce(0) { count, event in
            count + OverlayReducer.reduce(&state, event: event).count
        }
        return total + produced
    }

    now = now.advanced(by: .seconds(5))
    let dismissAllCount = OverlayReducer.reduce(&state, event: .dismissAll(lane: nil, now: now)).count
    let drainCount = state.orderedEntries.reduce(0) { count, entry in
        count + OverlayReducer.reduce(&state, event: .didRemove(id: entry.id, mountID: fixture.mountID, now: now)).count
    }
    let pauseCount = OverlayReducer.reduce(&state, event: .setRenderActivity(.paused, now: now)).count

    let idleWakeupSchedules: Int = (0..<fixture.idleProbes).reduce(0) { scheduled, _ in
        now = now.advanced(by: .milliseconds(16))
        let effects = OverlayReducer.reduce(&state, event: .wakeupFired(now: now))
        return scheduled + effects.count(where: isScheduledWakeup)
    }
    verifyCondition(state.lastScheduledWakeup == nil && idleWakeupSchedules == 0, label: "OverlayReducer 0.0Hz idle wakeup invariant")

    return Digest.compute { digest in
        digest.combine(lifecycleEffects + dismissAllCount + drainCount + pauseCount)
        digest.combine(state.orderedEntries.count)
        digest.combine(idleWakeupSchedules)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerRegimes(
        "Overlays/ReducerAndIdle0Hz",
        profile: .alloc,
        maxIterations: 250,
        build: makeOverlayScenario,
        measure: measureOverlayReducerArbitration,
    )
}
