internal import AppKit
internal import CustomDump
internal import Foundation
internal import Interface
internal import Observation
internal import Privacy
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import PrivacyUI

// --- [FIXTURES] ------------------------------------------------------------------------

private struct TriggerStyle: PrimitiveButtonStyle {
    let record: @MainActor (@escaping @MainActor () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        record { configuration.trigger() }
        return configuration.label
    }
}

private enum Container: CaseIterable {
    case form
    case stack
}

private func permission(_ id: String, _ status: Permission.Status = .notDetermined, request: (@Sendable () async -> Void)? = {}) -> Permission {
    Permission(id, title: LocalizedStringResource(stringLiteral: id), pane: "Tests", status: { status }, request: request)
}

private let histories: [(readings: [Permission.Status], gains: [Bool])] = [
    ([.granted, .granted], [false, false]), ([.notDetermined, .granted, .granted], [false, true, false]), ([.unavailable, .granted], [false, false]),
    ([.denied, .unavailable, .granted], [false, false, true]), ([.granted, .unavailable, .granted], [false, false, false]), ([.granted, .denied, .granted], [false, false, true])
]

private let offers: [(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?)] = [
    (.notDetermined, true, .allow), (.notDetermined, false, .settings), (.denied, true, .settings), (.granted, true, nil), (.restricted, true, nil), (.unavailable, true, nil)
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionAccessTests {

    // --- [READINGS]

    @Test(arguments: histories) func onlyAccessGainedAfterADecisionIsAnnounced(readings: [Permission.Status], gains: [Bool]) {
        var access = PermissionAccess()
        let announced = readings.map { status in
            let previous = access
            access.observe(status)
            return access.announcement(about: "Camera", since: previous) != nil
        }
        expectNoDifference(announced, gains)
    }

    @Test(arguments: offers) func aRowOffersOnlyAnActionThatCanChangeItsReading(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?) {
        var access = PermissionAccess()
        let camera = isRequestable ? permission("camera") : permission("camera", request: nil)
        expectNoDifference(access.action(for: camera), nil)
        access.observe(status)
        expectNoDifference(access.action(for: camera), action)
    }

    @Test func aQuestionLeftUnansweredLeadsToSettingsUntilTheAnswerChanges() {
        let camera = permission("camera")
        var access = PermissionAccess()
        func offered(after status: Permission.Status) -> PermissionAccess.Action? {
            access.observe(status)
            return access.action(for: camera)
        }
        access.observe(.notDetermined)
        access.attempt = .submitted(.allow)
        expectNoDifference(offered(after: .notDetermined), .allow)
        expectNoDifference(access.guidance(for: "Camera"), nil)
        access.conclude(with: .unanswered(.notDetermined(camera, to: "Studio")))
        #expect(access.guidance(for: "Camera")?.contains("Studio") == true)
        let statuses: [Permission.Status] = [.notDetermined, .unavailable, .notDetermined, .granted, .notDetermined]
        expectNoDifference(statuses.map(offered(after:)), [.settings, nil, .settings, nil, .allow])
        access.conclude(with: .unopened)
        expectNoDifference(access.attempt, nil)
    }

    // --- [OBSERVATION]

    @Test @MainActor func returningToTheApplicationReadsAgain() async throws {
        let observation = PermissionObservation()
        let camera = permission("camera", .denied)
        let following = Task { await observation.follow([camera]) }
        try #require(await Observations { observation.isReporting }.contains(true))
        expectNoDifference(observation.entries[camera]?.access.reading, .denied)
        expectNoDifference(observation.unobserved, [camera])
        NotificationCenter.default.post(NSApplication.DidBecomeActiveMessage())
        try #require(await Observations { observation.refreshes }.contains(1))
        following.cancel()
        await following.value
    }

    // --- [ROWS]

    @Test(arguments: Container.allCases) @MainActor private func eachRowAsksForItsOwnPermissionInAnyContainer(container: Container) async throws {
        let (questions, question) = AsyncStream<String>.makeStream()
        let granted = Recorded<String>()
        let items = ["camera", "microphone"].map { id in
            PermissionList.Item(
                Permission(
                    id, title: LocalizedStringResource(stringLiteral: id), pane: "Tests", status: { granted.elements.contains(id) ? .granted : .notDetermined },
                    request: {
                        granted.append(id)
                        question.yield(id)
                    }), symbol: .system("lock"))
        }
        let rows = Group {
            PermissionList(items, forResponsibleProcess: true)
            Text("Own row")
        }
        let mounted = Group {
            switch container {
            case .form: Form { rows }
            case .stack: DividedStack { rows }
            }
        }.buttonStyle(TriggerStyle { press in Task { press() } }).environment(\.openURL, OpenURLAction { _ in .discarded })
        await Offscreen().withWindow(mounted, size: CGSize(width: 420, height: 240)) { _ in
            var asked = questions.makeAsyncIterator()
            let first = await asked.next(isolation: #isolation)
            let second = await asked.next(isolation: #isolation)
            expectNoDifference(Set([first, second]), ["camera", "microphone"])
        }
    }

    @Test @MainActor func aLineDividesEachRowFromTheNext() {
        let items = ["camera", "microphone"].map { id in PermissionList.Item(permission(id), symbol: .system("lock")) }
        func height(spacing: CGFloat) -> CGFloat {
            let stack = DividedStack(spacing: spacing) {
                PermissionList(items, forResponsibleProcess: true)
                Text("Own row")
            }
            return Offscreen().host(stack).frame.height
        }
        expectNoDifference(height(spacing: 10) - height(spacing: 0), 40)
    }

    @Test @MainActor func aRowPressedTwiceAsksOnceAndRepeatsNoPermission() async throws {
        let (reads, read) = AsyncStream<Void>.makeStream()
        let (triggers, trigger) = AsyncStream<@MainActor () -> Void>.makeStream()
        let (requests, request) = Call<Void, Void>.held()
        let asked = Recorded<String>()
        let camera = Permission(
            "camera", title: "Camera", pane: "Tests",
            status: {
                read.yield()
                return .notDetermined
            },
            request: {
                asked.append("camera")
                try? await request(())
            })
        let granted = permission("microphone", .granted)
        let items = [granted, camera, granted].map { permission in PermissionList.Item(permission, symbol: .system("lock")) }
        let counts = Recorded<Int>()
        let list = Group(
            subviews: Group {
                PermissionList(items, forResponsibleProcess: true)
                Text("Own row")
            }
        ) { subviews in VStack { subviews }.onChange(of: subviews.count, initial: true) { _, count in counts.append(count) } }.buttonStyle(TriggerStyle { press in trigger.yield(press) })
        try await Offscreen().withWindow(list, size: CGSize(width: 420, height: 240)) { _ in
            var (readings, requested, presses) = (reads.makeAsyncIterator(), requests.makeAsyncIterator(), triggers.makeAsyncIterator())
            let press = try #require(await presses.next(isolation: #isolation))
            _ = await readings.next()
            press()
            press()
            let question = try #require(await requested.next())
            _ = await readings.next()
            question.answer()
            _ = await readings.next()
            _ = await readings.next()
            expectNoDifference(asked.elements, ["camera"])
        }
        expectNoDifference(Set(counts.elements), [3])
    }
}
