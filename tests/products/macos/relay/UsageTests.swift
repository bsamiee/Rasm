internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Testing

@testable import Relay

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Reading: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let reply: String
    let windows: [RateLimitKind: Double]
    let shown: [RateLimitKind]

    static func codex(_ name: String, _ limits: String, windows: [RateLimitKind: Double], shown: [RateLimitKind]) -> Self {
        Self(testDescription: name, reply: #"{"accountId":"org-1","ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex",\#(limits)}}"#, windows: windows, shown: shown)
    }
}

private func window(_ percent: Double, resetsIn seconds: TimeInterval?) throws -> RateLimitWindow {
    try RateLimitWindow(kind: .weekly, percent: percent, resetsAt: seconds.map(Date.testEpoch.addingTimeInterval), observedAt: .testEpoch)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct UsageTests {

    // --- [STORED_FILE]

    @MainActor @Test func storedAccountKeepsItsReadingInOrder() throws {
        let stored = #"""
            { "id": "6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10", "provider": "claude", "accountID": "ada", "email": "ada@example.com", "usageIsStale": true,
              "usage": { "observedAt": 757382400, "signInExpiresAt": 759110400, "blocks": { "includedUsage": true },
                "windows": [{ "kind": { "scope": { "account": {} }, "minutes": 10080, "isSecondary": false }, "percent": 62, "resetsAt": 757641600, "observedAt": 757382400 },
                  { "kind": { "scope": { "model": { "_0": "Sonnet" } }, "isSecondary": false }, "percent": 25, "observedAt": 757296000 }] } }
            """#
        let data = Data(stored.utf8)
        let model = try JSONDecoder().decode(AccountModel.self, from: data)
        let usage = try #require(model.usage)
        expectNoDifference(model.account.identifyingName, "ada@example.com")
        expectNoDifference(usage.windows.map(\.kind), [.weekly, RateLimitKind(.model("Sonnet"))])
        expectNoDifference(usage.windows.map(usage.isCurrent), [true, false])
        expectNoDifference(usage.reportedRestriction, .includedUsage)
        expectNoDifference(model.pendingUsage.reset, Date(timeIntervalSinceReferenceDate: 757_641_600))
        #expect(model.usageIsStale)
        expectNoDifference(try JSONValue(encoding: model), try JSONDecoder().decode(JSONValue.self, from: data))
    }

    @Test func laterReadingKeepsWindowsItLeavesOut() throws {
        let before = Date.testEpoch.addingTimeInterval(-600)
        let sonnet = try RateLimitWindow(kind: RateLimitKind(.model("Sonnet")), percent: 100, resetsAt: nil, observedAt: before)
        let earlier = AccountUsage(windows: [try window(40, resetsIn: 60), sonnet], observedAt: before, blocks: [.includedUsage: true])
        let later = AccountUsage(windows: [try window(20, resetsIn: 60)], observedAt: .testEpoch).retainingWindows(from: earlier)
        expectNoDifference(later.windows.map(\.percent), [20, 100])
        expectNoDifference(later.windows.map(later.isCurrent), [true, false])
        expectNoDifference(later.usedFraction(at: .testEpoch), 0.2)
        expectNoDifference(later.usedFraction(at: .testEpoch + 60), nil)
        expectNoDifference(later.retainedRestriction, .includedUsage)
    }

    @Test(
        arguments: [
            ([.spendControl: true], [:], .spendControl), ([.spendControl: true], [.includedUsage: false], .spendControl), ([.spendControl: true], [.spendControl: false], nil),
            ([.rateLimit: true], [.includedUsage: false], nil), ([.rateLimit: true], [.spendControl: false], .rateLimit), ([.includedUsage: true], [.workspaceCredits: true], nil)
        ] as [([AccountUsage.Restriction: Bool], [AccountUsage.Restriction: Bool], AccountUsage.Restriction?)]) func earlierBlockHoldsUntilAReportLiftsIt(
            earlier: [AccountUsage.Restriction: Bool], later: [AccountUsage.Restriction: Bool], retained: AccountUsage.Restriction?
        )
    {
        let previous = AccountUsage(observedAt: .testEpoch, blocks: earlier)
        expectNoDifference(AccountUsage(observedAt: .testEpoch, blocks: later).retainingWindows(from: previous).retainedRestriction, retained)
    }

    @MainActor @Test func accountWhoseReadingNoLongerDecodesKeepsItsPlace() throws {
        let stored =
            #"{ "id": "6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10", "provider": "claude", "accountID": "ada", "usage": { "observedAt": 757382400, "windows": [{ "kind": { "weekly": {} }, "percent": 62 }] } }"#
        let model = try JSONDecoder().decode(AccountModel.self, from: Data(stored.utf8))
        expectNoDifference(model.account.identity.accountID, "ada")
        #expect(model.usage == nil)
    }

    // --- [NOTICES]

    @MainActor @Test func resetNoticeStaysOnceDeliveredAndLeavesWithALiftedBlock() throws {
        let identity = try AccountIdentity(accountID: "ada", organizationID: nil, email: nil, plan: nil)
        let account = Account(id: UUID(), provider: .claude, identity: identity)
        func notices(_ percent: Double, at offset: TimeInterval) throws -> [AccountNotice] {
            AccountNotice.resets(of: [AccountModel(account, usage: AccountUsage(windows: [try window(percent, resetsIn: 60)], observedAt: .testEpoch))], at: .testEpoch + offset)
        }
        let waiting = try notices(100, at: 0)
        expectNoDifference(waiting.map(\.deliversAt), [.testEpoch + 60])
        expectNoDifference(try notices(40, at: 10).keepingDelivered(waiting, at: .testEpoch + 10), [])
        var delivered = try notices(2, at: 61).keepingDelivered(waiting, at: .testEpoch + 61)
        expectNoDifference(delivered, waiting)
        delivered.removeDelivered(at: .testEpoch + 61)
        expectNoDifference(delivered, [])
    }

    // --- [LIMITS]

    @Test(arguments: [(-0.1, false), (0, true), (100, true), (100.1, false)]) func percentageStaysWithinItsScale(percent: Double, isAccepted: Bool) throws {
        let refusal = Result { () throws(AccountError) in try RateLimitWindow(kind: .weekly, percent: percent, resetsAt: nil, observedAt: .testEpoch) }[case: \.failure]
        expectNoDifference(refusal?[case: \.outOfRange]?.percent, isAccepted ? nil : percent)
    }

    @Test func oneKindReportedTwiceKeepsItsTighterWindow() throws {
        let reported = [try window(32, resetsIn: 500), try window(88, resetsIn: 200), try window(88, resetsIn: 300)]
        expectNoDifference(IdentifiedArray(tightest: reported).map(\.resetsAt), [Date.testEpoch.addingTimeInterval(300)])
    }

    @Test(arguments: [(TimeInterval(59), "<1m"), (60, "1m"), (3_599, "59m"), (3_600, "1h"), (86_399, "23h 59m"), (86_400, "Thu 12:00 AM"), (518_399, "Mon 11:59 PM"), (518_400, "Jan 7")])
    func resetReadsShorterAsItNears(seconds: TimeInterval, text: String) throws {
        expectNoDifference(try window(50, resetsIn: seconds).resetText(at: .testEpoch, in: .testPOSIX, timeZone: .gmt)?.replacing("\u{202F}", with: " "), text)
    }

    @Test(arguments: [(0.0, "0%"), (0.4, "<1%"), (62.9, "62%"), (100, "100%")]) func percentageRoundsTowardWhatIsLeft(percent: Double, text: String) throws {
        expectNoDifference(try window(percent, resetsIn: nil).reading(at: .testEpoch, in: .testPOSIX, timeZone: .gmt), text)
        expectNoDifference(try window(percent, resetsIn: -5).reading(at: .testEpoch, in: .testPOSIX, timeZone: .gmt), "Reset")
    }

    // --- [REPLIES]

    @Test(arguments: [
        Reading.codex(
            "two durations", #""primary":{"usedPercent":40,"windowDurationMins":10080},"secondary":{"usedPercent":75,"windowDurationMins":20160}"#,
            windows: [.weekly: 40, RateLimitKind(minutes: 20_160): 75], shown: [RateLimitKind(minutes: 20_160)]),
        .codex("one duration twice", #""primary":{"usedPercent":35,"windowDurationMins":10080},"secondary":{"usedPercent":82,"windowDurationMins":10080}"#, windows: [.weekly: 82], shown: [.weekly]),
        .codex(
            "short beside weekly", #""primary":{"usedPercent":90,"windowDurationMins":300},"secondary":{"usedPercent":51,"windowDurationMins":10080}"#,
            windows: [RateLimitKind(minutes: 300): 90, .weekly: 51], shown: [.weekly]),
        .codex(
            "exhausted short beside weekly", #""primary":{"usedPercent":100,"windowDurationMins":300},"secondary":{"usedPercent":51,"windowDurationMins":10080}"#,
            windows: [RateLimitKind(minutes: 300): 100, .weekly: 51], shown: [RateLimitKind(minutes: 300)]),
        .codex("window out of range", #""primary":{"usedPercent":140,"windowDurationMins":300},"secondary":{"usedPercent":51,"windowDurationMins":10080}"#, windows: [.weekly: 51], shown: [.weekly])
    ]) private func codexReplyShowsItsTightestWindow(reading: Reading) throws {
        let identity = try AccountIdentity(accountID: "user-1", organizationID: "org-1", email: nil, plan: "pro")
        let usage = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(reading.reply.utf8)).usage(identity: identity, observedAt: .testEpoch)
        expectNoDifference(Dictionary(uniqueKeysWithValues: usage.windows.map { window in (window.kind, window.percent) }), reading.windows)
        expectNoDifference(usage.displayedWindows(at: .testEpoch).map(\.kind), reading.shown)
    }

    @Test func codexReplyNamesBucketsApartAndPutsItsOwnFirst() throws {
        let reply = #"""
            {"rateLimitsByLimitId":{"b":{"limitName":"Spark","primary":{"usedPercent":2,"windowDurationMins":60}},"a":{"limitName":"Spark","primary":{"usedPercent":1,"windowDurationMins":60}},
              "codex":{"primary":{"usedPercent":3,"windowDurationMins":60},"individualLimit":{"limit":"50","used":"5","remainingPercent":90,"resetsAt":0}}}}
            """#
        let identity = try AccountIdentity(accountID: "user-1", organizationID: "org-1", email: nil, plan: nil)
        let usage = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(reply.utf8)).usage(identity: identity, observedAt: .testEpoch)
        expectNoDifference(usage.windows.map(\.name), ["1h", "Spend limit", "Spark (a) 1h", "Spark (b) 1h"])
        expectNoDifference(usage.windows.map(\.percent), [3, 10, 1, 2])
    }

    @Test func codexReplyOfAnotherWorkspaceOrWithoutLimitsIsRefused() throws {
        let identity = try AccountIdentity(accountID: "user-1", organizationID: "org-1", email: nil, plan: nil)
        func refusal(_ reply: String) throws -> AccountError? {
            let limits = try JSONDecoder().decode(CodexProtocol.AccountRateLimits.self, from: Data(reply.utf8))
            return Result { () throws(AccountError) in try limits.usage(identity: identity, observedAt: .testEpoch) }[case: \.failure]
        }
        expectNoDifference(try refusal(#"{"accountId":"org-other"}"#)?[case: \.usageWorkspaceMismatch], "org-other")
        expectNoDifference(try refusal(#"{"accountId":"org-1","ordinaryUsageAllowed":true}"#)?[case: \.usageUnavailable]?.0, .openAI)
    }

    @Test func antigravityReplyShowsOneWindowPerGroup() throws {
        let reply = #"""
            {"command":{"data":{"groups":[
              {"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.25,"reset_time":"2026-12-20T08:29:20Z"},{"window":"5h","remaining_fraction":0.75}]},
              {"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":0.5,"reset_time":"1970-01-01T00:00:00Z"},{"window":"5h","disabled":true}]}]}}}
            """#
        let usage = try AntigravityUsageReport.decode(Data(reply.utf8)).usage(observedAt: .testEpoch)
        let shown = usage.displayedWindows(at: .testEpoch)
        expectNoDifference(usage.windows.map(\.percent), [75, 25, 50])
        expectNoDifference(shown.map(\.name), ["Gemini Weekly", "Claude and GPT Weekly"])
        expectNoDifference(shown.last?.resetsAt, nil)
    }
}
