internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Privacy
internal import ServiceManagement
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Fingerprint { case kept, dropped, renewed }

private let updates: [(code: Data?, removal: Int?, refusesRegistration: Bool, outcome: LaunchdService.Registration?, log: [String], fingerprint: Fingerprint)] = [
    (Data([1]), nil, false, .unchanged, [], .kept), (nil, nil, false, nil, [], .kept), (Data([2]), kSMErrorInternalFailure, false, nil, ["unregister"], .kept),
    (Data([2]), nil, true, nil, ["unregister", "register"], .dropped), (Data([2]), nil, false, .registered, ["unregister", "register"], .renewed),
    (Data([2]), kSMErrorJobNotFound, false, .registered, ["unregister", "register"], .renewed)
]

private let follows: [(requests: [Bool], granted: SMAppService.Status, log: [String])] = [
    ([true], .enabled, ["register", "relaunch off"]), ([true, false], .enabled, ["register", "relaunch off", "unregister"]), ([true], .requiresApproval, ["register", "settings"]),
    ([false, true], .requiresApproval, ["register", "settings"])
]

private let refusals: [(code: Int, refusal: LaunchdService.Refusal)] = [
    (kSMErrorLaunchDeniedByUser, .overridden), (kSMErrorAuthorizationFailure, .unauthorized), (kSMErrorInvalidSignature, .damaged), (kSMErrorInternalFailure, .incomplete)
]

private let approvals: [(status: SMAppService.Status, access: Permission.Status)] = [
    (.enabled, .granted), (.requiresApproval, .awaitingApproval), (.notRegistered, .notDetermined), (.notFound, .unavailable)
]

private final class Registry: Sendable {
    struct State: Sendable {
        var status = SMAppService.Status.notRegistered
        var granted = SMAppService.Status.enabled
        var code: Data? = Data([1])
        var refusedRemoval: Int?
        var refusesRegistration = false
        var isPermanent = true
        var runsInstalledCode = true
        var records: [LaunchdService.Kind: Data] = [:]
        var log: [String] = []

        mutating func record(_ call: String) { log.append(call) }
    }

    let state = Mutex(State())

    func operations(for bundle: URL) -> LaunchdService.Operations {
        LaunchdService.Operations(
            bundle: bundle, isApplication: true, isPermanent: { [self] _ in state.withLock(\.isPermanent) }, status: { [self] _ in state.withLock(\.status) },
            register: { [self] _ in
                let refusal: Refusal? = state.withLock { held in
                    held.log.append("register")
                    held.status = held.refusesRegistration ? .notRegistered : held.granted
                    return held.refusesRegistration ? Refusal("register") : nil
                }
                try (refusal.map(Result<Void, Refusal>.failure) ?? .success(())).get()
            },
            unregister: { [self] _ in
                let refusal: NSError? = state.withLock { held in
                    held.log.append("unregister")
                    held.status = held.refusedRemoval == nil || held.refusedRemoval == kSMErrorJobNotFound ? .notRegistered : held.status
                    return held.refusedRemoval.map { code in NSError(domain: SMAppServiceErrorDomain, code: code) }
                }
                try (refusal.map(Result<Void, NSError>.failure) ?? .success(())).get()
            },
            codeIdentity: { [self] _ in
                switch state.withLock(\.code) {
                case let code?: code
                case nil: throw Refusal("code")
                }
            }, runsInstalledCode: { [self] _ in state.withLock(\.runsInstalledCode) }, records: { [self] in state.withLock(\.records) },
            save: { [self] records in state.withLock { $0.records = records } }, openSettings: { [self] in state.withLock { $0.record("settings") } },
            disableRelaunch: { [self] in state.withLock { $0.record("relaunch off") } })
    }
}

func declare(_ label: String, _ keys: String, in bundle: URL) throws {
    let agents = bundle.appending(components: "Contents", "Library", "LaunchAgents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    let plist = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>\#(label)</string>\#(keys)</dict></plist>"#
    try Data(plist.utf8).write(to: agents.appending(component: "\(label).plist"))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct LaunchdServiceTests {
    @Test func aBundleThatCanDisappearRegistersNothing() async throws {
        let registry = Registry()
        registry.state.withLock { $0.isPermanent = false }
        let bundle = try TemporaryFolder.current.url
        let refused = await Result { () async throws(HostingError) in try await LaunchdService.mainApp.register(.request, using: registry.operations(for: bundle)) }
        expectNoDifference(refused[case: \.failure]?[case: \.temporaryPlace], bundle)
        expectNoDifference(registry.state.withLock(\.log), [])
    }

    @Test func aPlistRemovedWhileItsFolderIsReadLeavesItsNeighbors() throws {
        let root = try TemporaryFolder.current.url
        try ["first", "second", "third"].forEach { label in try declare(label, "<key>Program</key><string>/usr/bin/true</string>", in: root) }
        let services = try LaunchdService.declared(in: root) { file in
            try [file].filter { file in file.lastPathComponent == "second.plist" }.forEach { file in try FileManager.default.removeItem(at: file) }
            return true
        }
        expectNoDifference(services.map(\.label), ["first", "third"])
    }

    @Test func theServiceNameComesFromTheMachEntryAndAmbiguityIsReported() async throws {
        let root = try TemporaryFolder.current.url
        let services = "<key>MachServices</key><dict><key>disabled</key><false/><key>com.example.input</key><dict/></dict>"
        try declare("agent", "<key>Program</key><string>/usr/bin/true</string>" + services, in: root)
        let agents = root.appending(components: "Contents", "Library", "LaunchAgents")
        let daemons = root.appending(components: "Contents", "Library", "LaunchDaemons")
        try FileManager.default.moveItem(at: agents, to: daemons)
        let endpoint = try await LaunchdService.daemon(in: root)
        expectNoDifference(endpoint.name, "com.example.input")
        expectNoDifference(endpoint.service.label, "agent")
        try FileManager.default.copyItem(at: daemons.appending(component: "agent.plist"), to: daemons.appending(component: "second.plist"))
        await #expect(throws: HostingError.self) { try await LaunchdService.daemon(in: root) }
        let selected = try await LaunchdService.daemon(in: root) { job, _ in job.kind == .daemon(plistName: "second.plist") }
        expectNoDifference(selected.service.kind, .daemon(plistName: "second.plist"))
    }

    @Test func aToolCannotRegisterAsAnApplication() async throws {
        let registry = Registry()
        var operations = try registry.operations(for: TemporaryFolder.current.url)
        operations.isApplication = false
        let failure = await Result { () async throws(HostingError) in try await LaunchdService.mainApp.register(.request, using: operations) }.failure
        #expect(failure?.is(\.invalidBundle) == true)
        expectNoDifference(registry.state.withLock(\.log), [])
    }

    @Test func aJobKeepsRunningWhenItsClientCannotStop() async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        let operations = registry.operations(for: root)
        try await service.register(.enable, using: operations)
        registry.state.withLock { held in held.code = Data([2]) }
        let failure = await Result { () async throws(HostingError) in try await service.register(.enable, using: operations, beforeReplacing: { () async throws(HostingError) in throw .cancelled }) }
            .failure
        #expect(failure?.isCancellation == true)
        expectNoDifference(registry.state.withLock(\.log), ["register"])
    }

    @Test(arguments: updates) private func changedCodeReplacesItsJobAndAFailureKeepsWhatStillRuns(
        code: Data?, removal: Int?, refusesRegistration: Bool, outcome: LaunchdService.Registration?, log: [String], fingerprint: Fingerprint
    ) async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        let operations = registry.operations(for: root)
        let registration = try await service.register(.enable, using: operations)
        expectNoDifference(registration, .registered)
        let original = try #require(
            registry.state.withLock { held in
                (held.log, held.code, held.refusedRemoval, held.refusesRegistration) = ([], code, removal, refusesRegistration)
                return held.records.values.first
            })
        let updated = await Result { () async throws(HostingError) in try await service.register(.enable, using: operations) }
        expectNoDifference(updated[case: \.success], outcome)
        let (seen, stored) = registry.state.withLock { held in (held.log, held.records.values.first) }
        expectNoDifference(seen, log)
        switch fingerprint {
        case .kept: expectNoDifference(stored, original)
        case .dropped: expectNoDifference(stored, nil)
        case .renewed: #expect(stored != nil && stored != original, "\(String(describing: stored))")
        }
    }

    @Test(arguments: [false, true]) func aJobWaitingForApprovalOpensSettingsOnlyWhenAPersonAsks(isRequested: Bool) async throws {
        let registry = Registry()
        registry.state.withLock { $0.granted = .requiresApproval }
        let operations = try registry.operations(for: TemporaryFolder.current.url)
        let helper = LaunchdService.loginItem(identifier: "com.example.helper")
        let registrations = try await [helper.register(isRequested ? .request : .enable, using: operations), helper.register(isRequested ? .request : .enable, using: operations)]
        expectNoDifference(registrations, [.awaitingApproval, .awaitingApproval])
        expectNoDifference(registry.state.withLock(\.log), isRequested ? ["register", "settings", "settings"] : ["register"])
    }

    @Test func refreshingCannotEnableAJobThatWasRemoved() async throws {
        let registry = Registry()
        let operation = try registry.operations(for: TemporaryFolder.current.url)
        let result = try await LaunchdService.mainApp.register(.refresh, using: operation)
        expectNoDifference(result, .unchanged)
        expectNoDifference(registry.state.withLock(\.log), [])
    }

    @Test func approvalRevokedDuringDrainPreventsReplacement() async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        let operations = registry.operations(for: root)
        try await service.register(.request, using: operations)
        registry.state.withLock { $0.code = Data([2]) }
        let result = try await service.register(.refresh, using: operations) { registry.state.withLock { $0.status = .requiresApproval } }
        expectNoDifference(result, .awaitingApproval)
        expectNoDifference(registry.state.withLock(\.log), ["register"])
    }

    @Test(arguments: follows) func eachRequestIsAppliedInOrder(requests: [Bool], granted: SMAppService.Status, log: [String]) async throws {
        let registry = Registry()
        registry.state.withLock { $0.granted = granted }
        let operations = try registry.operations(for: TemporaryFolder.current.url)
        await LaunchdService.mainApp.follow(requests.async, using: operations) { _, refusal in #expect(refusal == nil) }
        expectNoDifference(registry.state.withLock(\.log), log)
    }

    @Test func aRefusalStandsUntilTheNextRequestSucceeds() async throws {
        let registry = Registry()
        registry.state.withLock { $0.refusesRegistration = true }
        let operations = try registry.operations(for: TemporaryFolder.current.url)
        let (requests, request) = AsyncStream<Bool>.makeStream()
        let reports = Recorded<Bool>()
        request.yield(true)
        await LaunchdService.loginItem(identifier: "com.example.helper").follow(requests, using: operations) { _, refusal in
            reports.append(refusal != nil)
            registry.state.withLock { $0.refusesRegistration = false }
            switch reports.elements.count {
            case 1: request.yield(true)
            default: request.finish()
            }
        }
        expectNoDifference(reports.elements, [true, false])
        expectNoDifference(registry.state.withLock(\.log), ["register", "register"])
    }

    @Test(arguments: refusals) func aRefusalKeepsItsCauseAndNamesWhatToDo(code: Int, refusal: LaunchdService.Refusal) async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        registry.state.withLock { held in (held.status, held.runsInstalledCode, held.refusedRemoval) = (.enabled, false, code) }
        let refused = await Result { () async throws(HostingError) in try await service.register(.enable, using: registry.operations(for: root)) }.failure
        expectNoDifference(refused?[case: \.registration]?.1, refusal)
        expectNoDifference((refused?[case: \.registration]?.cause).map(\.code), code)
        #expect(refused?.recoverySuggestion != nil)
    }

    @Test(arguments: [(true, LaunchdService.Registration.unchanged, []), (false, .registered, ["unregister", "register"])] as [(Bool, LaunchdService.Registration, [String])])
    func aRunningJobWithNoRecordIsReplacedOnlyWhereItRunsOlderCode(runsInstalledCode: Bool, registration: LaunchdService.Registration, log: [String]) async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        registry.state.withLock { held in (held.status, held.runsInstalledCode) = (.enabled, runsInstalledCode) }
        let operations = registry.operations(for: root)
        let adopted = try await service.register(.enable, using: operations)
        expectNoDifference(adopted, registration)
        let repeated = try await service.register(.enable, using: operations)
        expectNoDifference(repeated, .unchanged)
        expectNoDifference(registry.state.withLock(\.log), log)
    }

    @Test(arguments: [(SMAppService.Status.enabled, ["relaunch off"]), (.notRegistered, [])] as [(SMAppService.Status, [String])]) func anAppItsLoginItemStartsIsNotReopenedAtLoginToo(
        status: SMAppService.Status, log: [String]
    ) async throws {
        let registry = Registry()
        registry.state.withLock { $0.status = status }
        await LaunchdService.mainApp.disableRelaunch(using: try registry.operations(for: TemporaryFolder.current.url))
        expectNoDifference(registry.state.withLock(\.log), log)
    }

    // --- [APPROVAL]

    @Test(arguments: approvals) func eachRegistrationStatesItsOwnAccess(status: SMAppService.Status, access: Permission.Status) async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        registry.state.withLock { $0.status = status }
        let permission = service.permission(title: "Agent", using: registry.operations(for: root))
        let read = await permission.currentStatus()
        expectNoDifference(read, access)
        expectNoDifference(permission.id, .launchdJob("example.agent"))
        try FileManager.default.removeItem(at: root.appending(component: "Contents"))
        let afterRemoval = await permission.currentStatus()
        expectNoDifference(afterRemoval, access)
    }
}
