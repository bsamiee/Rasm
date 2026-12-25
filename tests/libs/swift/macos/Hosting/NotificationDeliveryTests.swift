internal import CustomDump
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct NotificationDeliveryTests {
    @Test func takesBackWhatItsScopeNoLongerWantsAndNothingOfAnother() {
        let pending = ["sign-in.ada", "sign-in.bo", "sign-in-help.ada", "limit.ada"]
        expectNoDifference(NotificationDelivery.stale(pending, keeping: ["sign-in.bo", "sign-in.cy"], in: "sign-in"), ["sign-in.ada"])
    }

    @Test func postsAnImmediateMessageOnceForAsLongAsItIsWanted() {
        let shown = NotificationDelivery.posted(["limit.bo"], wanted: ["sign-in.ada"], in: "sign-in")
        let withdrawn = NotificationDelivery.posted(shown, wanted: [], in: "sign-in")
        expectNoDifference([shown, withdrawn], [["limit.bo", "sign-in.ada"], ["limit.bo"]])
    }

    @Test func namesTheMessagesTheSystemRefusedSoTheyArePostedAgain() {
        expectNoDifference(NotificationDelivery.refused([("sign-in.ada", nil), ("sign-in.bo", .cancelled)]), ["sign-in.bo"])
    }

    @Test func aProcessThatIsNoAppDeliversNothing() { #expect(NotificationDelivery() == nil) }
}
