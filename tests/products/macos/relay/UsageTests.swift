internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import TestSupport
internal import Testing
internal import UserNotifications

@testable internal import Relay
@testable internal import RelayWidget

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
        let record = try JSONDecoder().decode(AccountRecord.self, from: data)
        let usage = try #require(record.usage)
        expectNoDifference(record.account.identifyingName, "ada@example.com")
        expectNoDifference(usage.windows.map(\.kind), [.weekly, RateLimitKind(.model("Sonnet"))])
        expectNoDifference(usage.windows.map(usage.isCurrent), [true, false])
        expectNoDifference(usage.reportedRestriction, .includedUsage)
        expectNoDifference(AccountModel(record).pendingUsage.reset, Date(timeIntervalSinceReferenceDate: 757_641_600))
        #expect(record.usageIsStale)
        expectNoDifference(try JSONValue(encoding: record), try JSONDecoder().decode(JSONValue.self, from: data))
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

    @Test func accountWhoseReadingNoLongerDecodesKeepsItsPlace() throws {
        let stored =
            #"{ "id": "6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10", "provider": "claude", "accountID": "ada", "usage": { "observedAt": 757382400, "windows": [{ "kind": { "weekly": {} }, "percent": 62 }] } }"#
        let record = try JSONDecoder().decode(AccountRecord.self, from: Data(stored.utf8))
        expectNoDifference(record.account.identity.accountID, "ada")
        #expect(record.usage == nil)
    }

    // --- [NOTICES]

    @MainActor @Test func resetNoticeFollowsItsWindowUntilTheSecondItFires() throws {
        let account = try Account.named("ada")
        func notices(_ percent: Double, reset: TimeInterval = 61.25, at offset: TimeInterval) throws -> [AccountNotice] {
            let usage = AccountUsage(windows: [try window(percent, resetsIn: reset)], observedAt: .testEpoch)
            return AccountNotice.resets(of: [AccountModel(.init(account: account, usage: usage))], at: .testEpoch + offset)
        }
        let waiting = try notices(100, at: 0)
        let trigger = try #require(waiting.first?.request.trigger as? UNCalendarNotificationTrigger)
        let fires = Date.testEpoch.addingTimeInterval(62)
        #expect(trigger.dateComponents.date == fires)
        expectNoDifference(try notices(100, at: 61.5), waiting)
        expectNoDifference(try notices(40, at: 0), [])
        expectNoDifference(try notices(100, at: 62), [])
        #expect(try notices(100, reset: 61.75, at: 0).first?.name != waiting.first?.name)
    }

    @MainActor @Test func eachExhaustedWindowKeepsItsOwnResetEvenWhenOnlyOneMeterIsShown() throws {
        let short = try RateLimitWindow(kind: .init(minutes: 300), percent: 100, resetsAt: .testEpoch + 90, observedAt: .testEpoch)
        let usage = AccountUsage(windows: [try window(100, resetsIn: 600), short], observedAt: .testEpoch)
        let model = AccountModel(.init(account: try .named("ada"), usage: usage))
        let notices = AccountNotice.resets(of: [model], at: .testEpoch)
        expectNoDifference(usage.displayedWindows(at: .testEpoch), [try window(100, resetsIn: 600)])
        expectNoDifference(notices.map(\.deliversAt), [.testEpoch + 600, .testEpoch + 90])
        expectNoDifference(notices.map(\.request.content.categoryIdentifier), ["switch", "switch"])
        model.isActive = true
        let after = AccountNotice.resets(of: [model], at: .testEpoch + 90)
        expectNoDifference(after.map(\.name), [try #require(notices.first).name])
        expectNoDifference(after.map(\.request.content.categoryIdentifier), [""])
        model.confirmUsage(false)
        expectNoDifference(AccountNotice.resets(of: [model], at: .testEpoch), [])
    }

    // --- [WIDGET]

    @MainActor @Test(arguments: [false, true]) func widgetPromisesAResetForCurrentReadingsAlone(stale: Bool) throws {
        let usage = AccountUsage(windows: [try window(62, resetsIn: 60)], observedAt: .testEpoch)
        let model = AccountModel(.init(account: try .named("ada"), usage: usage, usageIsStale: stale))
        let exhausted = AccountUsage(windows: [try window(100, resetsIn: nil)], observedAt: .testEpoch)
        let signedOut = AccountModel(.init(account: try .named("ada", with: .openAI), usage: exhausted, signIn: .missing))
        (model.isActive, signedOut.isActive) = (true, true)
        let entries = UsageEntry.changes(of: [model, signedOut])
        let resets: [Date] = stale ? [] : [Date.testEpoch.addingTimeInterval(60)]
        expectNoDifference(entries.map(\.date), [Date.testEpoch] + resets)
        let meter = try #require(entries.first?.accounts.first?.meters.first)
        expectNoDifference(meter.resetsAt, resets.first)
        expectNoDifference([meter.state(at: .testEpoch), meter.state(at: .testEpoch + 60)], stale ? [.previous, .previous] : [.current, .reset])
        expectNoDifference(entries.current(at: .testEpoch).highest?.meter.fraction, stale ? nil : 0.62)
        expectNoDifference(entries.current(at: .testEpoch + 60).highest?.meter.fraction, nil)
        let now = Date.testEpoch.addingTimeInterval(1)
        expectNoDifference(entries.timeline(at: now).map(\.date), [now] + resets)
    }

    @MainActor @Test func retainedMeterShowsItsPreviousValueAfterItsOldReset() throws {
        let previous = try window(62.9, resetsIn: 60)
        let earlier = AccountUsage(windows: [previous], observedAt: .testEpoch)
        let current = AccountUsage(observedAt: .testEpoch + 30).retainingWindows(from: earlier)
        let model = AccountModel(.init(account: try .named("ada"), usage: current))
        model.isActive = true
        let entries = UsageEntry.changes(of: [model])
        let meter = try #require(entries.first?.accounts.first?.meters.first)
        expectNoDifference(entries.map(\.date), [.testEpoch + 30])
        #expect(meter.resetsAt == nil)
        expectNoDifference(meter.state(at: .testEpoch + 60), .previous)
        expectNoDifference(meter.fraction.formattedUse(in: .testPOSIX), "62%")
        expectNoDifference(previous.reading(at: nil, in: .testPOSIX, timeZone: .gmt), "62%")
    }

    @Test(.temporaryFolder) func widgetReadsAFileOfAnEarlierReleaseAndNothingBeforeTheFirst() throws {
        let url = try TemporaryFolder.current.url.appending(path: "usage.json")
        expectNoDifference(try UsageFile(url).entries(), [])
        let stored = #"""
            [{"date":100,"accounts":[{"id":"6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10","service":"Claude","needsSignIn":false,
              "meters":[{"id":"w","name":"Weekly","fraction":0.5,"isCurrent":true},{"id":"p","name":"Prior","fraction":0.99,"resetsAt":110,"isCurrent":false}]},
              {"id":"58A9B554-895D-4BC1-98D4-38947779137B","service":"Other","needsSignIn":true,
              "meters":[{"id":"s","name":"Signed out","fraction":1,"isCurrent":true}]}]},
             {"date":110,"accounts":[{"id":"6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10","service":"Claude","needsSignIn":false,
              "meters":[{"id":"w","name":"Weekly","fraction":0.004,"isCurrent":true}]}]},
             {"date":120,"accounts":[{"id":"6F0A2C5E-0B6B-4B7E-9C55-0C6E1B3B7A10","service":"Claude","needsSignIn":false,
              "meters":[{"id":"w","name":"Weekly","fraction":0,"isCurrent":true}]}]}]
            """#
        try Data(stored.utf8).write(to: url)
        let entries = try UsageFile(url).entries()
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let prior = try #require(entries.first?.accounts.first?.meters.last)
        expectNoDifference([prior.state(at: start + 9), prior.state(at: start + 10)], [.previous, .reset])
        expectNoDifference(entries.current(at: start - 1).accounts, [])
        expectNoDifference(entries.current(at: start).highest?.meter.name, "Weekly")
        expectNoDifference(entries.timeline(at: start + 9).map(\.date), [start + 9, start + 10, start + 20])
        let after = entries.timeline(at: start + 10)
        expectNoDifference(after.map(\.date), [start + 10, start + 20])
        expectNoDifference(after.map { $0.highest?.meter.fraction.formattedUse(in: .testPOSIX) }, ["<1%", "0%"])
    }

    // --- [LIMITS]

    @Test(arguments: [(Double.zero.nextDown, false), (0, true), (100, true), (Double(100).nextUp, false), (.infinity, false), (-.infinity, false), (.nan, false)]) func percentageStaysWithinItsScale(
        percent: Double, isAccepted: Bool
    ) {
        let result = Result { () throws(AccountError) in try RateLimitWindow(kind: .weekly, percent: percent, resetsAt: nil, observedAt: .testEpoch) }
        expectNoDifference(result[case: \.success]?.percent, isAccepted ? percent : nil)
        expectNoDifference(result[case: \.failure]?[case: \.outOfRange]?.percent.bitPattern, isAccepted ? nil : percent.bitPattern)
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
        let fresh = try window(percent, resetsIn: nil)
        expectNoDifference(fresh.fraction.formattedUse(in: .testPOSIX), text)
        expectNoDifference(fresh.reading(at: .testEpoch, in: .testPOSIX, timeZone: .gmt), text)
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
        let usage = try JSONDecoder.snakeCase.decode(AntigravityUsageReport.self, from: Data(reply.utf8)).usage(observedAt: .testEpoch)
        let shown = usage.displayedWindows(at: .testEpoch)
        expectNoDifference(usage.windows.map(\.percent), [75, 25, 50])
        expectNoDifference(shown.map(\.name), ["Gemini Weekly", "Claude and GPT Weekly"])
        expectNoDifference(shown.last?.resetsAt, nil)
    }
}
