internal import CasePathsCore
internal import CustomDump
internal import Foundation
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

private final class Registry: Sendable {
    struct State: Sendable {
        var status = SMAppService.Status.notRegistered
        var granted = SMAppService.Status.enabled
        var code: Data? = Data([1])
        var refusedRemoval: Int?
        var refusesRegistration = false
        var stored: Data?
        var log: [String] = []
    }

    let state = Mutex(State())

    func operations(for bundle: URL) -> LaunchdService.Operations {
        LaunchdService.Operations(
            bundle: bundle, isReadOnly: { _ in false }, status: { [self] _ in state.withLock(\.status) },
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
            }, stored: { [self] _ in state.withLock(\.stored) }, save: { [self] fingerprint, _ in state.withLock { $0.stored = fingerprint } })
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
    @Test(arguments: [("/private/var/folders/x/AppTranslocation/4F1C/d/Editor.app", false, false), ("/Volumes/Editor/Editor.app", true, false), ("/Applications/Editor.app", false, true)])
    func aBundleThatCanDisappearRegistersNothing(path: String, isReadOnly: Bool, isPermanent: Bool) {
        let bundle = URL(filePath: path, directoryHint: .isDirectory)
        let place = Result { () throws(HostingError) in
            try LaunchdService.requirePermanentPlace(of: bundle) { _ in isReadOnly }
            return true
        }
        expectNoDifference(place[case: \.failure]?[case: \.temporaryPlace], isPermanent ? nil : bundle)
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

    @Test(arguments: updates) private func changedCodeReplacesItsJobAndAFailureKeepsWhatStillRuns(
        code: Data?, removal: Int?, refusesRegistration: Bool, outcome: LaunchdService.Registration?, log: [String], fingerprint: Fingerprint
    ) async throws {
        let root = try TemporaryFolder.current.url
        try declare("example.agent", "<key>BundleProgram</key><string>Contents/MacOS/Agent</string>", in: root)
        let service = try #require(LaunchdService.declared(in: root).first)
        let registry = Registry()
        let operations = registry.operations(for: root)
        let registration = try await service.register(using: operations)
        expectNoDifference(registration, .registered)
        let original = try #require(
            registry.state.withLock { held in
                (held.log, held.code, held.refusedRemoval, held.refusesRegistration) = ([], code, removal, refusesRegistration)
                return held.stored
            })
        let updated = await Result { () async throws(HostingError) in try await service.register(using: operations) }
        expectNoDifference(updated[case: \.success], outcome)
        let (seen, stored) = registry.state.withLock { held in (held.log, held.stored) }
        expectNoDifference(seen, log)
        switch fingerprint {
        case .kept: expectNoDifference(stored, original)
        case .dropped: expectNoDifference(stored, nil)
        case .renewed: #expect(stored != nil && stored != original, "\(String(describing: stored))")
        }
    }

    @Test func aJobAPersonHasNotApprovedIsAskedForOnce() async throws {
        let registry = Registry()
        registry.state.withLock { $0.granted = .requiresApproval }
        let operations = try registry.operations(for: TemporaryFolder.current.url)
        let helper = LaunchdService.loginItem(identifier: "com.example.helper")
        let registrations = try await [helper.register(using: operations), helper.register(using: operations)]
        expectNoDifference(registrations, [.requestedApproval, .awaitingApproval])
        expectNoDifference(registry.state.withLock(\.log), ["register"])
    }
}
