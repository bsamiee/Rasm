internal import AppKit
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Interface
internal import Observation
internal import Privacy
internal import SwiftUI
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import PrivacyUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let histories: [(readings: [Permission.Status], announcements: [String?])] = [
    ([.granted, .granted], [nil, nil]), ([.notDetermined, .granted, .granted], [nil, "Camera allowed", nil]), ([.unavailable, .granted], [nil, nil]),
    ([.denied, .unavailable, .granted], [nil, nil, "Camera allowed"]), ([.granted, .unavailable, .granted], [nil, nil, nil]), ([.granted, .denied, .granted], [nil, nil, "Camera allowed"])
]

private let offers: [(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?)] = [
    (.notDetermined, true, .allow), (.notDetermined, false, .settings), (.awaitingApproval, true, .settings), (.denied, true, .settings), (.granted, true, nil), (.restricted, true, nil),
    (.unavailable, true, .refresh)
]

private enum Container: CaseIterable, Codable {
    case form
    case stack
}

private struct TriggerStyle: PrimitiveButtonStyle {
    let record: @MainActor (@escaping @MainActor () -> Void) -> Void
    var removed: (@MainActor () -> Void)?

    func makeBody(configuration: Configuration) -> some View { configuration.label.onAppear { record { configuration.trigger() } }.onDisappear { removed?() } }
}

private func permission(_ id: String, _ status: Permission.Status = .notDetermined, request: (@Sendable () async throws(PrivacyError) -> Void)? = {}) -> Permission {
    Permission(.other(id), settings: .privacy(LocalizedStringResource(stringLiteral: id), anchor: id), reading: .immediate { status }, request: request)
}

private enum Feature: String {
    case alerts
    case capture
    case sharing
}

private func feature(_ id: Feature, _ items: [PermissionList.Item], isOptional: Bool = false, isUsed: Bool = true) -> PermissionFeature {
    PermissionFeature(id, title: LocalizedStringResource(stringLiteral: id.rawValue), symbol: .system("lock"), items: items, isOptional: isOptional, isUsed: { isUsed })
}

@MainActor private func monitor(
    _ features: [PermissionFeature] = [], center: NotificationCenter = NotificationCenter(), request: @escaping @Sendable ([Permission]) async -> [PrivacyError] = { _ in [] },
    announce: @escaping @MainActor @Sendable (AttributedString?) -> Void = { _ in }, relaunch: (@MainActor @Sendable () -> Void)? = nil, progress: PermissionMonitor.Progress = .init(),
    save: @escaping @Sendable (PermissionMonitor.Progress) -> Void = { _ in }
) -> PermissionMonitor {
    PermissionMonitor(
        features, operations: .init(center: center, workspace: center, request: request, relaunch: relaunch, announce: announce, progress: { _ in progress }, save: { progress, _ in save(progress) }),
        progressKey: "tests")
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionMonitorTests {
    @Test @MainActor func unreadableProgressSurvivesUntilAnExplicitRestart() {
        let saves = Mutex(0)
        let operations = PermissionMonitor.Operations(progress: { _ in throw CocoaError(.propertyListReadCorrupt) }, save: { _, _ in saves.withLock { $0 += 1 } })
        let monitor = PermissionMonitor([], operations: operations, progressKey: "setup")
        monitor.finishSetup()
        expectNoDifference(monitor.progressFailure, .read)
        expectNoDifference(saves.withLock(\.self), 0)
        monitor.restartSetup()
        expectNoDifference(monitor.progressFailure, nil)
        expectNoDifference(saves.withLock(\.self), 1)
    }

    private let windowSize = CGSize(width: 420, height: 240)
    private let items = ["camera", "microphone"].map { id in PermissionList.Item(permission(id), symbol: .system("lock")) }

    // --- [READINGS]

    @Test(arguments: histories) func onlyAccessGainedAfterADecisionIsAnnounced(readings: [Permission.Status], announcements: [String?]) {
        var access = PermissionAccess()
        let announced = readings.map { status in
            let previous = access
            access.observe(status)
            return access.announcement(about: "Camera", since: previous).map { message in String(localized: message) }
        }
        expectNoDifference(announced, announcements)
    }

    @Test(arguments: offers) func aRowOffersOnlyAnActionThatCanChangeItsReading(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?) {
        var access = PermissionAccess()
        let camera = isRequestable ? permission("camera") : permission("camera", request: nil)
        expectNoDifference(access.actions(for: camera), [])
        access.observe(status)
        expectNoDifference(access.actions(for: camera).first, action)
    }

    @Test(arguments: [nil, "Studio"] as [String?]) func aPromptLeadsToSettingsUntilTheAnswerChanges(responsible: String?) {
        let camera = permission("camera")
        var access = PermissionAccess()
        func offered(after status: Permission.Status) -> PermissionAccess.Action? {
            access.observe(status)
            return access.actions(for: camera).first
        }
        access.observe(.notDetermined)
        let isOffered = access.submit(.allow, for: camera)
        #expect(isOffered)
        expectNoDifference(offered(after: .notDetermined), .allow)
        expectNoDifference(access.guidance(for: camera)?.isUrgent, false)
        access.conclude(with: responsible.map { .unanswered(.notDetermined(camera, to: $0)) })
        expectNoDifference(access.guidance(for: camera)?.isUrgent, responsible != nil)
        let statuses: [Permission.Status] = [.notDetermined, .unavailable, .notDetermined, .granted, .notDetermined]
        expectNoDifference(statuses.map(offered(after:)), [.settings, .refresh, .settings, nil, .allow])
        access.conclude(with: .unopened)
        expectNoDifference(access.attempt, nil)
    }

    // --- [OBSERVATION]

    @Test @MainActor func returningToTheAppReadsAgainAndARefusalOpensItsPage() async throws {
        let center = NotificationCenter()
        let status = Mutex(Permission.Status.denied)
        let camera = Permission(.camera, settings: .privacy("Camera", anchor: "Camera"), reading: .immediate { status.withLock(\.self) })
        let (triggers, trigger) = AsyncStream<@MainActor () -> Void>.makeStream()
        let (removals, removed) = AsyncStream<Void>.makeStream()
        let (announcements, announce) = AsyncStream<String?>.makeStream()
        let (destinations, open) = AsyncStream<URL>.makeStream()
        let monitor = monitor(
            center: center,
            request: { _ in
                Issue.record("A denied permission must open Settings")
                return []
            }, announce: { message in announce.yield(message.map { String($0.characters) }) })
        let rows = PermissionList(monitor, items: [.init(camera, symbol: .system("camera"))], animation: .instant).buttonStyle(
            TriggerStyle(record: { press in trigger.yield(press) }, removed: { removed.yield() })
        ).environment(
            \.openURL,
            OpenURLAction { url in
                open.yield(url)
                return .handled
            })
        try await Offscreen().withWindow(rows, size: windowSize) { window in
            var presses = triggers.makeAsyncIterator()
            let press = try await presses.requireNext()
            window.layoutIfNeeded()
            expectNoDifference(monitor[camera], .denied)
            press()
            let destination = try await destinations.requireFirst()
            expectNoDifference(destination, camera.settings.url)
            status.withLock { $0 = .granted }
            center.post(NSApplication.DidBecomeActiveMessage())
            let message = try await announcements.compactMap(\.self).requireFirst()
            expectNoDifference(message, "Camera allowed")
            try await removals.requireFirst()
        }
    }

    @Test @MainActor func aMonitorAnswersWithNoRowShownAndEndsWithItsTask() async throws {
        let (reads, read) = AsyncStream<Void>.makeStream()
        let granted = Permission(
            .microphone, settings: .privacy("Microphone", anchor: "Microphone"),
            reading: .awaited {
                read.yield()
                return .granted
            })
        let monitor = monitor([feature(.capture, [.init(granted, symbol: .system("mic"))])])
        let running = Task { await monitor.run() }
        var readings = reads.makeAsyncIterator()
        try await readings.requireNext()
        let status = try await Observations { monitor[granted] }.compactMap(\.self).requireFirst()
        expectNoDifference(status, .granted)
        monitor.refresh()
        try await readings.requireNext()
        running.cancel()
        await running.value
    }

    @Test(
        arguments: [
            (.granted, .denied, true, false, ["urgent"]), (.granted, .denied, false, false, []), (.granted, .denied, true, true, []), (.denied, .denied, true, false, ["alerts"]),
            (.granted, .granted, true, false, []), (.limited, .denied, true, false, ["alerts", "urgent"])
        ] as [(Permission.Status, Permission.Status, Bool, Bool, [String])]) @MainActor func onlyAUsedFeatureReportsItsMissingGrantAndADependentOneAfterItsParent(
            alerts: Permission.Status, urgent: Permission.Status, isUsed: Bool, isOptional: Bool, missing: [String]
        ) async
    {
        let (parent, child) = (permission("alerts", alerts), permission("urgent", urgent))
        let items: [PermissionList.Item] = [.init(parent, symbol: .system("bell")), .init(child, symbol: .system("bell.badge"), prerequisite: parent)]
        let monitor = monitor([feature(.alerts, items, isOptional: isOptional, isUsed: isUsed)])
        let running = Task { await monitor.run() }
        _ = await Observations { monitor[parent] != nil && monitor[child] != nil }.contains(true)
        expectNoDifference(monitor.items.map(\.id), [.other("alerts"), .other("urgent")])
        expectNoDifference(monitor.missing.map(\.id), missing.map(Permission.ID.other))
        running.cancel()
        await running.value
    }

    // --- [ROWS]

    @Test @MainActor func aLineDividesEachRowFromTheNext() {
        let list = monitor()
        func height(spacing: CGFloat) -> CGFloat {
            let stack = DividedStack(spacing: spacing) {
                PermissionList(list, items: items)
                Text("Own row")
            }
            return Offscreen().host(stack).frame.height
        }
        expectNoDifference(height(spacing: 10) - height(spacing: 0), 40)
    }

    @Test @MainActor func aRowPressedTwiceAsksOnceAndRepeatsNoPermission() async throws {
        let (reads, read) = AsyncStream<String>.makeStream()
        let (triggers, trigger) = AsyncStream<@MainActor () -> Void>.makeStream()
        let (questions, ask) = Call<[Permission], [PrivacyError]>.held()
        let asked = Recorded<Permission>()
        func recorded(_ id: String, _ status: Permission.Status) -> Permission {
            Permission(
                .other(id), settings: .privacy(LocalizedStringResource(stringLiteral: id), anchor: id),
                reading: .awaited {
                    read.yield(id)
                    return status
                }, request: {})
        }
        let (camera, granted) = (recorded("camera", .notDetermined), recorded("microphone", .granted))
        let repeated = [granted, camera, granted].map { permission in PermissionList.Item(permission, symbol: .system("lock")) }
        let counts = Recorded<Int>()
        let monitor = monitor(request: { permissions in
            permissions.forEach(asked.append)
            do { return try await ask(permissions) } catch {
                Issue.record(error)
                return []
            }
        })
        let list = Group(
            subviews: Group {
                PermissionList(monitor, items: repeated)
                Text("Own row")
            }
        ) { subviews in VStack { subviews }.onChange(of: subviews.count, initial: true) { _, count in counts.append(count) } }.buttonStyle(TriggerStyle { press in trigger.yield(press) })
        try await Offscreen().withWindow(list, size: windowSize) { _ in
            var readings = reads.makeAsyncIterator()
            let opening = try await Set([readings.requireNext(), readings.requireNext()])
            expectNoDifference(opening, ["camera", "microphone"])
            expectNoDifference(asked.elements, [])
            var presses = triggers.makeAsyncIterator()
            var requests = questions.makeAsyncIterator()
            let press = try await presses.requireNext()
            press()
            press()
            let request = try await requests.requireNext()
            expectNoDifference(request.input, [camera])
            request.answer([.notDetermined(camera, to: "Studio")])
            let refreshed = try await Set([readings.requireNext(), readings.requireNext()])
            expectNoDifference(refreshed, opening)
            expectNoDifference(asked.elements, [camera])
        }
        expectNoDifference(Set(counts.elements), [3])
    }

    @Test(arguments: [(true, nil), (false, "System Settings did not open for Camera.")] as [(Bool, String?)]) func aRejectedLinkIsAnnouncedAndUrgent(isOpened: Bool, announcement: String?) {
        let camera = permission("Camera", .denied)
        var access = PermissionAccess()
        access.observe(.denied)
        let previous = access
        let isOffered = access.submit(.settings, for: camera)
        #expect(isOffered)
        access.conclude(with: isOpened ? .opened : .unopened)
        expectNoDifference(access.announcement(about: camera.title, since: previous).map { message in String(localized: message) }, announcement)
        expectNoDifference(access.guidance(for: camera)?.isUrgent, true)
        access.observe(.granted)
        expectNoDifference(access.guidance(for: camera)?.isUrgent, false)
    }

    @Test func openingSettingsAloneDoesNotMeanTheAppNeedsToRelaunch() {
        let input = Permission(.listenEvent, settings: .privacy("Input", anchor: "Input"), reading: .immediate { .denied })
        var access = PermissionAccess()
        access.observe(.denied)
        _ = access.submit(.settings, for: input)
        access.conclude(with: .opened)
        access.observe(.denied)
        expectNoDifference(access.actions(for: input), [.settings, .refresh])
        access.requiresRelaunch = true
        expectNoDifference(access.actions(for: input), [.relaunch, .settings, .refresh])
    }

    @Test func aRefusedRequestStatesItsCauseAndRecoveryAndStaysUrgent() {
        let service = permission("service")
        var access = PermissionAccess()
        access.observe(.notDetermined)
        _ = access.submit(.allow, for: service)
        access.conclude(with: .refreshing(.request(NSError(domain: "Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Refused.", NSLocalizedRecoverySuggestionErrorKey: "Try again."]))))
        access.observe(.notDetermined)
        expectNoDifference(access.guidance(for: service)?.isUrgent, true)
        expectNoDifference(access.actions(for: service), [.allow, .settings, .refresh])
    }

    // --- [SETUP]

    @Test @MainActor func setupAsksForTheChosenFeaturesAloneAndResumesWhereItStopped() async {
        func item(_ id: String, _ status: Permission.Status) -> PermissionList.Item { .init(permission(id, status), symbol: .system("lock")) }
        let (given, refused, open, unused) = (item("given", .granted), item("refused", .denied), item("open", .notDetermined), item("unused", .denied))
        let features = [feature(.capture, [given, refused]), feature(.alerts, [refused, open]), feature(.sharing, [unused])]
        let saved = Recorded<PermissionMonitor.Progress>()
        let first = monitor(features, save: saved.append)
        let running = Task { await first.run() }
        _ = await Observations { first.items.allSatisfy { item in first[item.permission] != nil } }.contains(true)
        first.progress.choices[Feature.sharing.rawValue] = false
        expectNoDifference(first.steps.map(\.id), [given.id, refused.id, open.id])
        expectNoDifference(first.unanswered?.id, refused.id)
        first.deferFeature(Feature.capture.rawValue)
        expectNoDifference(first.unanswered?.id, refused.id)
        first.progress.choices[Feature.alerts.rawValue] = false
        expectNoDifference(first.unanswered?.id, nil)
        first.progress.choices[Feature.alerts.rawValue] = true
        first.deferFeature(Feature.alerts.rawValue)
        expectNoDifference(first.unanswered?.id, nil)
        running.cancel()
        await running.value
        let resumed = monitor(features, progress: saved.elements.last ?? .init())
        let following = Task { await resumed.run() }
        _ = await Observations { resumed.items.allSatisfy { item in resumed[item.permission] != nil } }.contains(true)
        expectNoDifference(resumed.unanswered?.id, nil)
        resumed.restartSetup()
        expectNoDifference(resumed.unanswered?.id, refused.id)
        expectNoDifference(resumed.steps.map(\.id), [given.id, refused.id, open.id])
        following.cancel()
        await following.value
    }

    @Test @MainActor func aFinishedGuideStaysOpenUntilTheChoicesAreSaved() {
        let capture = feature(.capture, items)
        var completions = 0
        var next = Result<Void, CocoaError>.failure(CocoaError(.fileWriteUnknown))
        let model = PermissionMonitor([capture], operations: .init(save: { _, _ in try exchange(&next, with: .success(())).get() }), progressKey: "setup")
        model.finishSetup { completions += 1 }
        #expect(!model.isSetupFinished)
        expectNoDifference(model.progressFailure, .write)
        expectNoDifference(completions, 0)
        model.saveProgress()
        #expect(model.isSetupFinished)
        model.select(capture, enabled: false)
        expectNoDifference(completions, 1)
    }

    @Test @MainActor func aNewRequirementReopensOnlyItsFeature() {
        let original = feature(.capture, items)
        let first = monitor([original])
        first.deferFeature(original.id)
        first.finishSetup()
        let unchanged = monitor([original], progress: first.progress)
        #expect(unchanged.isSetupFinished)
        let sharing = feature(.sharing, [items[0]])
        let expanded = monitor([original, sharing], progress: first.progress)
        #expect(!expanded.isSetupFinished)
        expectNoDifference(expanded.steps.map(\.id), [items[0].id])
        let changed = monitor([feature(.capture, items + [.init(permission("other"), symbol: .system("lock"))])], progress: first.progress)
        #expect(!changed.isSetupFinished)
        expectNoDifference(changed.steps.map(\.id), [.other("camera"), .other("microphone"), .other("other")])
    }

    @Test(arguments: Container.allCases) @MainActor private func eachRowAsksForItsOwnPermissionInAnyContainer(container: Container) async {
        let (questions, question) = AsyncStream<[Permission]>.makeStream()
        let asked = Recorded<Permission>()
        let monitor = monitor(request: { permissions in
            permissions.forEach(asked.append)
            question.yield(asked.elements)
            return []
        })
        let rows = Group {
            PermissionList(monitor, items: items)
            Text("Own row")
        }
        let mounted = Group {
            switch container {
            case .form: Form { rows }
            case .stack: DividedStack { rows }
            }
        }.buttonStyle(TriggerStyle { press in Task { press() } }).environment(\.openURL, OpenURLAction { _ in .discarded })
        await Offscreen().withWindow(mounted, size: windowSize) { _ in
            let expected = Set(items.map(\.id))
            let questions = await questions.first { @Sendable requests in Set(requests).count >= expected.count }
            expectNoDifference(Set((questions ?? []).map(\.id)), expected)
        }
    }
}
