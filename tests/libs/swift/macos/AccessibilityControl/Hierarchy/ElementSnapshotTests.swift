internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import CustomDump
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl

// --- [TESTS] ---------------------------------------------------------------------------

struct ElementSnapshotTests {
    private let process = ProcessInstance(pid: 701, started: 100)
    private let reads = Recorded<[NSAccessibility.Attribute]>()

    @Test(arguments: [(false, "Draft"), (true, nil)] as [(Bool, String?)]) func textThatTurnsSecretDuringItsReadIsWithheld(turnsSecret: Bool, title: String?) async throws {
        let calls = HostCalls.synthetic(process) { [reads] _, names in
            let isSecret = turnsSecret && !reads.elements.isEmpty
            reads.append(names)
            return names.map { name -> AnyObject in
                switch name {
                case .containsProtectedContent: isSecret as NSNumber
                case .subrole: NSAccessibility.Subrole.searchField.rawValue as NSString
                default: "Draft" as NSString
                }
            }
        }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let snapshot = try await client.application(process).snapshot(.init(attributes: [.title], excludingProtectedContent: true))
        expectNoDifference(snapshot.values[.title], title.map { .text(value: $0) })
        expectNoDifference(snapshot.isProtected, .success(turnsSecret))
        expectNoDifference(reads.elements, [[.subrole, .containsProtectedContent], [.title, .subrole, .containsProtectedContent]])
    }

    @Test(arguments: [(.value(.bool(value: true)), .success(true)), (.unanswered, .failure(.unanswered))] as [(AttributeObservation<Int>, Result<Bool, AccessibilityError>)])
    func noLaterAnswerClearsAnElementOnceItsProbeFoundItSecretOrFailed(last: AttributeObservation<Int>, expected: Result<Bool, AccessibilityError>) {
        let clear: [NSAccessibility.Attribute: AttributeValue<Int>] = [.subrole: .text(value: NSAccessibility.Subrole.searchField.rawValue), .containsProtectedContent: .bool(value: false)]
        let probed = ElementSnapshot<Int>(
            id: 1,
            observations: [
                .init(name: .title, observation: .value(.text(value: "Draft"))), .init(name: .subrole, observation: .value(.text(value: NSAccessibility.Subrole.searchField.rawValue))),
                .init(name: .containsProtectedContent, observation: .value(.bool(value: false))), .init(name: .containsProtectedContent, observation: last)
            ])
        let readings = [probed, probed.map { $0 + 1 }, probed.merging([.containsProtectedContent: .bool(value: false)]), probed.merging(clear)]
        expectNoDifference(readings.map(\.isProtected), Array(repeating: expected, count: readings.count))
        let half = ElementSnapshot<Int>(id: 1, values: clear.filter { name, _ in name == .containsProtectedContent })
        expectNoDifference(half.merging(clear.filter { name, _ in name == .subrole }).isProtected, .failure(.missing))
        expectNoDifference(ElementSnapshot<Int>(id: 1, values: clear).merging([.containsProtectedContent: .bool(value: true)]).isProtected, .success(true))
    }

    @Test(arguments: [(4, nil, 12), (3, nil, nil), (5, nil, nil), (4, 20, 12), (4, 12, nil)] as [(Int, Int?, Int?)]) func aPageWithoutACountContinuesOnlyWhenItCameBackFull(
        limit: Int, count: Int?, next: Int?
    ) {
        let page = ElementSnapshot<Int>.Field(
            name: .children, observation: .value(.list(values: (1...4).map { child in .element(id: child) })), count: count, offset: 8, countError: count == nil ? .unanswered : nil)
        expectNoDifference(page.nextOffset(requesting: limit), next)
    }

    @Test func aStoppingBatchPreservesTheNativeFailureWithoutRetry() async throws {
        let process = ProcessInstance(pid: 310, started: 41)
        var calls = HostCalls.synthetic(process)
        let options = Recorded<AXCopyMultipleAttributeOptions>()
        calls.copyAttributes = { _, _, requested, _ in
            options.append(requested)
            return .attributeUnsupported
        }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let application = try client.application(process)
        let request = ElementSnapshotRequest(attributes: [.title, .value], options: .stopOnError, retryingOmissions: true)
        await #expect(throws: AccessibilityError.accessibility(.init(.attributeUnsupported))) { try await application.snapshot(request) }
        expectNoDifference(options.elements, [.stopOnError])
    }

    @Test func anElementThatChangedRoleRegainsTheAttributesItsOldRoleLeftOut() async throws {
        let roles = [NSAccessibility.Role.button, .textField, .textField]
        let calls = HostCalls.synthetic(process) { [reads] _, names in
            let role = roles[reads.elements.count]
            reads.append(names)
            return names.map { name in (name == .role ? role.rawValue : "typed") as NSString }
        }
        let client = AccessibilityClient(policy: .init(roleCacheCapacity: 1), clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let element = try client.application(process)
        let request = ElementSnapshotRequest(attributes: [.role, .title, .selectedText], rolesByAttribute: [.selectedText: [.textField]])
        let snapshots = [try await element.snapshot(request), try await element.snapshot(request)]
        expectNoDifference(snapshots.map { $0.values[.selectedText] }, [nil, .text(value: "typed")])
        expectNoDifference(reads.elements, [[.role, .title, .selectedText], [.role, .title], [.role, .title, .selectedText]])
    }
}
