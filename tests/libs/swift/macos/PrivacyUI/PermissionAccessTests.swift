internal import AppKit
internal import CustomDump
internal import Foundation
internal import Host
internal import Interface
internal import Privacy
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import PrivacyUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let histories: [(readings: [Permission.Status], announcements: [String?])] = [
    ([.granted, .granted], [nil, nil]), ([.notDetermined, .granted, .granted], [nil, "Camera allowed", nil]), ([.unavailable, .granted], [nil, nil]),
    ([.denied, .unavailable, .granted], [nil, nil, "Camera allowed"]), ([.granted, .unavailable, .granted], [nil, nil, nil]), ([.granted, .denied, .granted], [nil, nil, "Camera allowed"])
]

private let offers: [(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?)] = [
    (.notDetermined, true, .allow), (.notDetermined, false, .settings), (.denied, true, .settings), (.granted, true, nil), (.restricted, true, nil), (.unavailable, true, nil)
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

private func permission(_ id: String, _ status: Permission.Status = .notDetermined, request: (@Sendable () async -> Void)? = {}) -> Permission {
    Permission(id, title: LocalizedStringResource(stringLiteral: id), pane: "Tests", status: { status }, request: request)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionAccessTests {

    // --- [READINGS]

    @Test(arguments: histories) func onlyAccessGainedAfterADecisionIsAnnounced(readings: [Permission.Status], announcements: [String?]) {
        var access = PermissionAccess()
        let announced = readings.map { status in
            let previous = access
            access.observe(status)
            return access.announcement(about: "Camera", since: previous)
        }
        expectNoDifference(announced, announcements)
    }

    @Test(arguments: offers) func aRowOffersOnlyAnActionThatCanChangeItsReading(status: Permission.Status, isRequestable: Bool, action: PermissionAccess.Action?) {
        var access = PermissionAccess()
        let camera = isRequestable ? permission("camera") : permission("camera", request: nil)
        expectNoDifference(access.action(for: camera), nil)
        access.observe(status)
        expectNoDifference(access.action(for: camera), action)
    }

    @Test(arguments: [nil, "Studio"] as [String?]) func aPromptLeadsToSettingsUntilTheAnswerOrPolicyChanges(responsible: String?) {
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
        access.conclude(with: responsible.map { .unanswered(.notDetermined(camera, to: $0)) })
        expectNoDifference(access.guidance(for: "Camera"), responsible.map { "Turn on camera for \($0) in System Settings, under Privacy & Security." })
        expectNoDifference(access.resettingRequest.action(for: camera), .allow)
        let statuses: [Permission.Status] = [.notDetermined, .unavailable, .notDetermined, .granted, .notDetermined]
        expectNoDifference(statuses.map(offered(after:)), [.settings, nil, .settings, nil, .allow])
        access.conclude(with: .unopened)
        expectNoDifference(access.attempt, nil)
    }

    // --- [OBSERVATION]

    @Test @MainActor func activationRetriesAFailedObservationAndAWakeRestoresTheSettingsAction() async throws {
        let center = NotificationCenter()
        let fallback = Recorded<Bool>()
        let camera = Permission("camera", title: "Camera", pane: "Tests") {
            fallback.append(Thread.isMainThread)
            return .denied
        }
        let registrations = Recorded<Set<Permission>>()
        let (changes, change) = AsyncStream<[Permission: Permission.Status]>.makeStream()
        let (triggers, trigger) = AsyncStream<@MainActor () -> Void>.makeStream()
        let (removals, removed) = AsyncStream<Void>.makeStream()
        let (announcements, announce) = AsyncStream<String>.makeStream()
        let (destinations, open) = AsyncStream<URL>.makeStream()
        let rows = PermissionList([.init(camera, symbol: .system("camera"))], animation: .instant).rows(
            observe: { permissions throws(PrivacyError) in
                registrations.append(permissions)
                switch registrations.elements.count {
                case 1: throw .host(HostError.absent(.notification("tests.camera")))
                default: return (changes, [])
                }
            },
            request: { _, _ in
                Issue.record("A denied permission must open Settings")
                return []
            }, center: center, announce: { message in announce.yield(message) }
        ).buttonStyle(TriggerStyle(record: { press in trigger.yield(press) }, removed: { removed.yield() })).environment(
            \.openURL,
            OpenURLAction { url in
                open.yield(url)
                return .handled
            })
        try await Offscreen().withWindow(rows, size: CGSize(width: 420, height: 240)) { window in
            var presses = triggers.makeAsyncIterator()
            _ = try #require(await presses.next(isolation: #isolation))
            window.layoutIfNeeded()
            expectNoDifference(fallback.elements, [false])
            expectNoDifference(registrations.elements, [[camera]])
            center.post(NSApplication.DidBecomeActiveMessage())
            change.yield([camera: .granted])
            var messages = announcements.makeAsyncIterator()
            let message = await messages.next(isolation: #isolation)
            expectNoDifference(message, "Camera allowed")
            expectNoDifference(registrations.elements, [[camera], [camera]])
            try #require(await removals.contains { _ in true })
            change.yield([camera: .denied])
            let press = try #require(await presses.next(isolation: #isolation))
            press()
            var links = destinations.makeAsyncIterator()
            let destination = await links.next(isolation: #isolation)
            expectNoDifference(destination, camera.settingsURL)
        }
    }

    // --- [ROWS]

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

    @Test(arguments: [true, false]) @MainActor func aRowPressedTwiceAsksOnceAndRepeatsNoPermission(responsible: Bool) async throws {
        let (reads, read) = AsyncStream<Set<Permission>>.makeStream()
        let (triggers, trigger) = AsyncStream<@MainActor () -> Void>.makeStream()
        let (questions, ask) = Call<[Permission], [PrivacyError]>.held()
        let asked = Recorded<Bool>()
        let camera = permission("camera")
        let granted = permission("microphone", .granted)
        let items = [granted, camera, granted].map { permission in PermissionList.Item(permission, symbol: .system("lock")) }
        let counts = Recorded<Int>()
        let list = Group(
            subviews: Group {
                PermissionList(items, forResponsibleProcess: responsible).rows(
                    observe: { permissions in
                        read.yield(permissions)
                        return (AsyncStream<[Permission: Permission.Status]> { changes in changes.yield([camera: .notDetermined, granted: .granted]) }, [])
                    },
                    request: { permissions, forResponsibleProcess in
                        asked.append(forResponsibleProcess)
                        do { return try await ask(permissions) } catch {
                            Issue.record(error)
                            return []
                        }
                    }, center: NotificationCenter(), announce: { _ in })
                Text("Own row")
            }
        ) { subviews in VStack { subviews }.onChange(of: subviews.count, initial: true) { _, count in counts.append(count) } }.buttonStyle(TriggerStyle { press in trigger.yield(press) })
        try await Offscreen().withWindow(list, size: CGSize(width: 420, height: 240)) { _ in
            var readings = reads.makeAsyncIterator()
            var presses = triggers.makeAsyncIterator()
            var requests = questions.makeAsyncIterator()
            let press = try #require(await presses.next(isolation: #isolation))
            let opening = await readings.next(isolation: #isolation)
            expectNoDifference(opening, [granted, camera])
            expectNoDifference(asked.elements, [])
            press()
            press()
            let request = try #require(await requests.next(isolation: #isolation))
            expectNoDifference(request.input, [camera])
            request.answer([.notDetermined(camera, to: "Studio")])
            let refreshed = await readings.next(isolation: #isolation)
            expectNoDifference(refreshed, opening)
            expectNoDifference(asked.elements, [responsible])
        }
        expectNoDifference(Set(counts.elements), [3])
    }

    @Test(arguments: Container.allCases) @MainActor private func eachRowAsksForItsOwnPermissionInAnyContainer(container: Container) async throws {
        let (questions, question) = AsyncStream<String>.makeStream()
        let granted = Recorded<Permission>()
        let items = ["camera", "microphone"].map { id in PermissionList.Item(permission(id), symbol: .system("lock")) }
        let rows = Group {
            PermissionList(items, forResponsibleProcess: true).rows(
                observe: { permissions in
                    let answer = Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, granted.elements.contains(permission) ? Permission.Status.granted : .notDetermined) })
                    return (AsyncStream<[Permission: Permission.Status]> { changes in changes.yield(answer) }, [])
                },
                request: { permissions, _ in
                    permissions.forEach { permission in
                        granted.append(permission)
                        question.yield(permission.id)
                    }
                    return []
                }, center: NotificationCenter(), announce: { _ in })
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
}
