internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Encoding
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

private let limits: [(executable: Int?, explicit: Duration?, limit: Duration?)] = [
    (nil, nil, nil), (nil, .seconds(25), .seconds(25)), (20, nil, .seconds(20)), (20, .seconds(25), .seconds(20)), (30, .seconds(25), .seconds(25))
]

extension AppLifecycle {
    fileprivate init(
        observability: Observability = .inherited, selecting items: (@MainActor ([LaunchdService]) throws -> [LaunchdService])? = nil, _ services: @escaping @MainActor () throws -> [any Service]
    ) {
        self.init(scopes: [AppLifecycleTests.self], observability: observability, services: services)
        updates = nil
        shutdownSignals = []
        loginItems = items
        operations = .init(discover: { [] }, register: { _ throws(HostingError) in throw .activationRefused(.regular) })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AppLifecycleTests {
    private let logger = Logger(label: "test") { _ in InMemoryLogHandler() }

    // --- [SERVICES]

    @Test @MainActor func aRefusedSelectionBuildsNoService() async {
        let refusing = AppLifecycle(
            selecting: { _ in throw Refusal("selection") },
            {
                Issue.record("Services were built")
                return []
            })
        let refusal = await HostingError.failure(of: refusing.run)?[case: \.source] as? Refusal
        expectNoDifference(refusal, Refusal("selection"))
    }

    @Test(arguments: [true, false]) @MainActor func aFailedRegistrationEndsOnlyAProgramWithNoOtherWork(hasWork: Bool) async {
        await confirmation(expectedCount: hasWork ? 1 : 0) { worked in
            let running = AppLifecycle(selecting: { _ in [.loginItem(identifier: "com.example.helper")] }, { hasWork ? [ClosureService { worked() }] : [] })
            let ended = await HostingError.failure(of: running.run)?.is(\.activationRefused)
            expectNoDifference(ended, hasWork ? nil : true)
        }
    }

    @Test(arguments: [nil, Refusal("worker")]) @MainActor func servicesCloseInReverseOnceOneEnds(refusal: Refusal?) async throws {
        let log = Recorded<String>()
        let (drains, drain) = Call<Void, Void>.held()
        let running = AppLifecycle {
            [
                ClosureService {
                    try await gracefulShutdown()
                    log.append("listener")
                },
                ClosureService {
                    try await gracefulShutdown()
                    try await drain(())
                    log.append("client")
                }, ClosureService { try refusal?.raise() }
            ]
        }
        async let run = HostingError.failure { () async throws(HostingError) in try await running.run() }
        let pending = try await drains.requireFirst()
        expectNoDifference(log.elements, [])
        pending.answer()
        let ended = await run
        expectNoDifference(log.elements, ["client", "listener"])
        expectNoDifference(ended?[case: \.source] as? Refusal, refusal)
    }

    @Test(.temporaryFolder, arguments: limits) @MainActor func onlyTheRunningJobAndTheCallerLimitAShutdown(executable: Int?, explicit: Duration?, limit: Duration?) throws {
        let root = try TemporaryFolder.current.url
        let own = try ProcessInstance.current().executable().url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        let jobs = [("helper", "/usr/bin/true", 5)] + (executable.map { seconds in [("current", own, seconds)] } ?? [])
        try jobs.forEach { label, program, seconds in try declare(label, "<key>Program</key><string>\(program)</string><key>ExitTimeOut</key><integer>\(seconds)</integer>", in: root) }
        var limited = AppLifecycle { [] }
        limited.shutdownLimit = explicit
        let configuration = try limited.configuration(companions: [], primary: [], declared: LaunchdService.declared(in: root), logger: logger)
        expectNoDifference(configuration.maximumGracefulShutdownDuration, limit)
    }

    // --- [DELEGATE]

    @Test @MainActor func aLaunchHandedToAnotherCopyTerminatesOnce() {
        let delegate = AppLifecycle.Delegate(preparing: {}, launch: { _ in })
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        var endings = 0
        delegate.finish(terminate: { endings += 1 }, reply: { Issue.record("No quit request is waiting") })
        delegate.finish(terminate: { endings += 1 }, reply: { Issue.record("No quit request is waiting") })
        expectNoDifference(endings, 1)
    }

    @Test @MainActor func aQuitBeforeAnyServiceRunsEndsAtOnce() {
        let delegate = AppLifecycle.Delegate(preparing: {}, launch: { _ in })
        expectNoDifference(delegate.shouldTerminate(), .terminateNow)
        #expect(!delegate.attach(ServiceGroup(services: [], logger: logger)))
    }

    @Test @MainActor func aQuitWhileServicesAreBuiltWaitsForTheLaunchToEnd() {
        let (launched, launch) = AsyncStream<Void>.makeStream()
        let delegate = AppLifecycle.Delegate(preparing: {}, launch: { _ in _ = await launched.first { @Sendable _ in true } })
        let host: any NSApplicationDelegate = delegate
        host.applicationWillFinishLaunching?(Notification(name: NSApplication.willFinishLaunchingNotification))
        host.applicationDidFinishLaunching?(Notification(name: NSApplication.didFinishLaunchingNotification))
        expectNoDifference(delegate.shouldTerminate(), .terminateLater)
        #expect(!delegate.attach(ServiceGroup(services: [], logger: logger)))
        var answers: [String] = []
        delegate.finish(terminate: { answers.append("terminate") }, reply: { answers.append("reply") })
        expectNoDifference(answers, ["reply"])
        launch.finish()
    }

    @Test @MainActor func everyLaterQuitWaitsForTheServicesAndGetsOneReply() async throws {
        let (starts, start) = AsyncStream<Void>.makeStream()
        let group = ServiceGroup(
            services: [
                ClosureService {
                    start.yield()
                    try await gracefulShutdown()
                }
            ], logger: logger)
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
        async let running: Void = group.run()
        _ = await starts.first { @Sendable _ in true }
        #expect(delegate.shouldHandleReopen { true })
        #expect(!delegate.shouldHandleReopen { false })
        expectNoDifference([delegate.shouldTerminate(), delegate.shouldTerminate()], [.terminateLater, .terminateLater])
        #expect(!delegate.shouldHandleReopen { true })
        try await running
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
            let identity = AppIdentity(configuration: configuration, preferences: [:], environment: [:])
            @MainActor func install() async -> HostingError? {
                let lifecycle = AppLifecycle(observability: .process(identity: identity, watchdog: nil)) { throw Refusal("services") }
                return await HostingError.failure(of: lifecycle.run)
            }
            let (initial, repeated) = await (install(), install())
            expectNoDifference(initial?[case: \.source] as? Refusal, Refusal("services"))
            #expect(repeated?.is(\.observabilityInstalled) == true)
        }
    }
}
