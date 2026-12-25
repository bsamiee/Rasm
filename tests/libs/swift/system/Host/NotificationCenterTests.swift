internal import CustomDump
internal import Foundation
internal import Host
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Source: Sendable {}

private struct Announced<Subject: AnyObject>: NotificationCenter.MainActorMessage { let number: Int }

private struct Settled<Subject: AnyObject>: NotificationCenter.AsyncMessage {}

extension NotificationCenter.MessageIdentifier where Self == NotificationCenter.BaseMessageIdentifier<Announced<Source>> { fileprivate static var announced: Self { .init() } }

extension NotificationCenter.MessageIdentifier where Self == NotificationCenter.BaseMessageIdentifier<Settled<Source>> { fileprivate static var settled: Self { .init() } }

// --- [TESTS] ---------------------------------------------------------------------------

struct NotificationCenterTests {
    @Test(.timeLimit(.minutes(1))) func newsBetweenTheCallAndTheFirstReadIsKept() async {
        let (center, source) = (NotificationCenter(), Source())
        let (numbers, settled) = (AsyncStream(\.number) { observer in center.addObserver(of: source, for: .announced, using: observer) }, center.signals(of: Source.self, for: .settled))
        await MainActor.run {
            center.post(Announced<Source>(number: 9), subject: Source())
            [1, 2].forEach { number in center.post(Announced<Source>(number: number), subject: source) }
        }
        center.post(Settled<Source>(), subject: source)
        let read = await numbers.prefix(2).reduce(into: []) { read, number in read.append(number) }
        expectNoDifference(read, [1, 2])
        await settled.prefix(1).reduce(()) { _, _ in }
    }
}
