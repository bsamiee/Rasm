internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import Processes
internal import ServiceLifecycle
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private func lifecycle(registering helpers: [LaunchdService]? = nil, _ services: @escaping @MainActor () throws(any Error) -> [any Service]) -> AppLifecycle {
    var lifecycle = AppLifecycle(scopes: [AppLifecycleTests.self], observability: .inherited, services: services)
    lifecycle.updates = nil
    lifecycle.shutdownSignals = []
    lifecycle.loginItems = helpers.map { helpers -> @MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService] in { _ in helpers } }
    lifecycle.operations = .init(discover: { [] }, register: { _ throws(HostingError) in throw .activationRefused(.regular) })
    return lifecycle
}

@MainActor private func failure(of lifecycle: AppLifecycle) async -> HostingError? {
    do throws(HostingError) {
        try await lifecycle.run()
        return nil
    } catch { return error }
}

@MainActor private func installs(_ identity: AppIdentity) async -> [HostingError?] {
    func installation() async -> HostingError? {
        var lifecycle = AppLifecycle(scopes: [AppLifecycleTests.self], observability: .process(identity: identity, watchdog: nil)) { throw Refusal("services") }
        lifecycle.updates = nil
        lifecycle.loginItems = nil
        return await failure(of: lifecycle)
    }
    return [await installation(), await installation()]
}

private let limits: [(executable: Int?, explicit: Duration?, limit: Duration?)] = [
    (nil, nil, nil), (nil, .seconds(25), .seconds(25)), (20, nil, .seconds(20)), (20, .seconds(25), .seconds(20)), (30, .seconds(25), .seconds(25))
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AppLifecycleTests {

    // --- [SERVICES]

    @Test @MainActor func aRefusedSelectionBuildsNoService() async {
        var refusing = lifecycle {
            Issue.record("Services were built")
            return []
        }
        refusing.loginItems = { _ in throw Refusal("selection") }
        let refusal = await failure(of: refusing)?[case: \.source] as? Refusal
        expectNoDifference(refusal, Refusal("selection"))
    }

    @Test(arguments: [true, false]) @MainActor func aFailedRegistrationEndsOnlyAProgramWithNoOtherWork(hasWork: Bool) async {
        let worked = Recorded<String>()
        let running = lifecycle(registering: [.loginItem(identifier: "com.example.helper")]) { hasWork ? [ClosureService { worked.append("worked") }] : [] }
        let ended = await failure(of: running)?.is(\.activationRefused)
        expectNoDifference(ended, hasWork ? nil : true)
        expectNoDifference(worked.elements, hasWork ? ["worked"] : [])
    }

    @Test(arguments: [nil, Refusal("worker")]) @MainActor func servicesCloseInReverseOnceOneEnds(refusal: Refusal?) async throws {
        let log = Recorded<String>()
        let (drains, drain) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        let running = lifecycle {
            [
                ClosureService {
                    try await gracefulShutdown()
                    log.append("listener")
                },
                ClosureService {
                    try await gracefulShutdown()
                    drain.yield()
                    _ = await releases.first { @Sendable _ in true }
                    log.append("client")
                }, ClosureService { try (refusal.map(Result<Void, Refusal>.failure) ?? .success(())).get() }
            ]
        }
        let run = Task { @MainActor in await failure(of: running) }
        _ = await drains.first { @Sendable _ in true }
        expectNoDifference(log.elements, [])
        release.yield()
        let ended = await run.value
        expectNoDifference(log.elements, ["client", "listener"])
        expectNoDifference(ended?[case: \.source] as? Refusal, refusal)
    }

    @Test(.temporaryFolder, arguments: limits) @MainActor func onlyTheRunningJobAndTheCallerLimitAShutdown(executable: Int?, explicit: Duration?, limit: Duration?) throws {
        let root = try TemporaryFolder.current.url
        let own = try ProcessInstance.current().executable().url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let jobs = [("helper", "/usr/bin/true", 5)] + (executable.map { seconds in [("current", own, seconds)] } ?? [])
        try jobs.forEach { label, program, seconds in try declare(label, "<key>Program</key><string>\(program)</string><key>ExitTimeOut</key><integer>\(seconds)</integer>", in: root) }
        var limited = lifecycle { [] }
        limited.shutdownLimit = explicit
        let configuration = try limited.configuration(companions: [], primary: [], declared: LaunchdService.declared(in: root), logger: Logger(label: "test") { _ in InMemoryLogHandler() })
        expectNoDifference(configuration.maximumGracefulShutdownDuration, limit)
    }

    // --- [DELEGATE]

    @Test @MainActor func aQuitBeforeAnyServiceRunsEndsAtOnce() {
        let delegate = AppLifecycle.Delegate(preparing: {}, launch: { _ in })
        expectNoDifference(delegate.shouldTerminate(), .terminateNow)
        #expect(!delegate.attach(ServiceGroup(services: [], logger: Logger(label: "test") { _ in InMemoryLogHandler() })))
    }

    @Test @MainActor func everyLaterQuitWaitsForTheServicesAndGetsOneReply() async throws {
        let (starts, start) = AsyncStream<Void>.makeStream()
        let group = ServiceGroup(
            services: [
                ClosureService {
                    start.yield()
                    try await gracefulShutdown()
                }
            ], logger: Logger(label: "test") { _ in InMemoryLogHandler() })
        let (launches, launch) = AsyncStream<Void>.makeStream()
        let launched = Recorded<Void>()
        let delegate = AppLifecycle.Delegate(
            preparing: {},
            launch: { _ in
                launched.append(())
                launch.yield()
            })
        let notice = Notification(name: NSApplication.didFinishLaunchingNotification)
        let host: any NSApplicationDelegate = delegate
        host.applicationDidFinishLaunching?(notice)
        host.applicationWillFinishLaunching?(notice)
        host.applicationDidFinishLaunching?(notice)
        _ = await launches.first { @Sendable _ in true }
        #expect(delegate.attach(group))
        let running = Task { try await group.run() }
        _ = await starts.first { @Sendable _ in true }
        #expect(host.applicationShouldHandleReopen?(.shared, hasVisibleWindows: false) == true)
        expectNoDifference([delegate.shouldTerminate(), delegate.shouldTerminate()], [.terminateLater, .terminateLater])
        #expect(host.applicationShouldHandleReopen?(.shared, hasVisibleWindows: false) == false)
        try await running.value
        var answers: [String] = []
        let answer = { delegate.finish(terminate: { answers.append("terminate") }, reply: { answers.append("reply") }) }
        answer()
        answer()
        expectNoDifference(answers, ["reply"])
        expectNoDifference(launched.elements.count, 1)
        expectNoDifference(delegate.shouldTerminate(), .terminateNow)
    }

    // --- [OBSERVABILITY]

    @Test(.temporaryFolder) func aProcessInstallsItsObservabilityOnceEvenWhenTheServicesFail() async throws {
        let folder = try TemporaryFolder.current.url
        await #expect(processExitsWith: .success) { [folder = folder as URL] in
            let configuration = AppIdentity.Configuration(identifier: "com.example.observed", defaultLogsDirectory: folder, defaultStateDirectory: folder)
            let failures = await installs(AppIdentity(configuration: configuration, preferences: [:], environment: [:]))
            expectNoDifference(failures.map { $0?.is(\.observabilityInstalled) }, [false, true])
        }
    }
}
