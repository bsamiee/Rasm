internal import CasePathsCore
internal import Configuration
internal import CustomDump
internal import Darwin
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct AppIdentityTests {
    @Test(.temporaryFolder) func applicationStateRoundTripsOutsidePreferences() throws {
        let directory = try TemporaryFolder.current.url
        let identity = AppIdentity(configuration: .init(identifier: "com.example.editor", defaultStateDirectory: directory), preferences: [:], environment: [:])
        let file = "jobs"
        let jobs = [LaunchdService.Kind.mainApp: Data([1])]
        try identity.save(jobs, to: file)
        let restored = try identity.read([LaunchdService.Kind: Data].self, from: file)
        expectNoDifference(restored, jobs)
        #expect(identity.preferences.isEmpty)
    }

    @Test func theEnvironmentAnswersAheadOfPreferencesAndPreferencesAheadOfDefaults() {
        let base = URL(filePath: "/tmp/identity", directoryHint: .isDirectory)
        func identity(_ environment: [String: String]) -> AppIdentity {
            AppIdentity(
                configuration: .init(identifier: "com.example.probe", environmentPrefix: "PROBE", defaultStateDirectory: base),
                preferences: [AbsoluteConfigKey(["output", "dir"]): ConfigValue(.string("/tmp/preferred"), isSecret: false)], environment: environment)
        }
        let stated = identity(["PROBE_OUTPUT_DIR": "/tmp/stated", "PROBE_STATE_DIR": "/tmp/state"])
        expectNoDifference([stated.logs, stated.state].map { $0.path(percentEncoded: false) }, ["/tmp/stated/PROBE/logs/", "/tmp/state/"])
        let unstated = identity([:])
        expectNoDifference([unstated.logs, unstated.state].map { $0.path(percentEncoded: false) }, ["/tmp/preferred/PROBE/logs/", "/tmp/identity/"])
    }

    @Test(.temporaryFolder) func aStoredSettingStaysInItsOwnDomainAndIsReadAtOnce() async throws {
        let folder = try TemporaryFolder.current.url
        await #expect(processExitsWith: .success) { [folder = folder as URL] in
            let home = folder.path(percentEncoded: false)
            try #require(unsafe setenv("HOME", home, 1) == 0)
            try #require(unsafe setenv("CFFIXED_USER_HOME", home, 1) == 0)
            let domain = "com.example.identity.\(UUID().uuidString)"
            let suite = "\(domain).shared"
            let application = try #require(UserDefaults(suiteName: domain))
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer {
                application.removePersistentDomain(forName: domain)
                defaults.removePersistentDomain(forName: suite)
            }
            let identity = AppIdentity(configuration: .init(identifier: suite), preferences: [:], environment: [:])
            let key = "identity"
            application.set("application", forKey: key)
            application.addSuite(named: suite)
            try identity.store("first", forKey: ConfigKey(key))
            try identity.store(Date(timeIntervalSince1970: 1_700_000_000), forKey: "stamped")
            try identity.store([NSNumber(value: 1), NSNumber(value: 2.5)], forKey: "mixed")
            try identity.store(["flags": ["wide": true]], forKey: "nested")
            expectNoDifference(identity.settings.string(forKey: ConfigKey(key)), "first")
            expectNoDifference(identity.settings.int(forKey: "stamped"), 1_700_000_000)
            expectNoDifference(identity.settings.doubleArray(forKey: "mixed"), [1, 2.5])
            expectNoDifference(defaults.dictionary(forKey: "nested") as? [String: [String: Bool]], ["flags": ["wide": true]])
            expectNoDifference(application.string(forKey: key), "application")
            expectNoDifference(defaults.string(forKey: key), "first")
            let refusal = #expect(throws: HostingError.self) { try identity.store(URL(string: "https://example.com"), forKey: ConfigKey(key)) }
            expectNoDifference(refusal?.is(\.source), true)
            expectNoDifference(identity.settings.string(forKey: ConfigKey(key)), "first")
            try identity.store(nil, forKey: ConfigKey(key))
            expectNoDifference(identity.settings.string(forKey: ConfigKey(key)), nil)
            expectNoDifference(defaults.persistentDomain(forName: suite)?[key] as? String, nil)
            expectNoDifference(application.string(forKey: key), "application")
        }
    }

    @Test func aSettingIsWarnedAboutAgainOnlyOnceItWasCorrected() {
        let (settings, store) = (AppIdentity.UnrecognizedSettings(), InMemoryLogHandler())
        let logger = Logger(label: "settings") { _ in store }
        let logged = [["loud"], ["loud"], [], ["loud"]].map { rejected in
            settings.parsed("log.level", rejected: rejected, accepting: ["info"])
            settings.log(to: logger)
            return store.entries.map { entry in entry.metadata["value"]?.description }
        }
        expectNoDifference(logged, [["loud"], ["loud"], ["loud"], ["loud", "loud"]])
    }

    @Test func theDomainEveryProgramSharesTakesNoSetting() {
        let identity = AppIdentity(configuration: .init(identifier: UserDefaults.globalDomain), preferences: [:], environment: [:])
        let refusal = #expect(throws: HostingError.self) { try identity.store(true, forKey: "shared") }
        expectNoDifference(refusal?[case: \.unavailablePreferences], UserDefaults.globalDomain)
    }
}
