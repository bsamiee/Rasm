internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

final class FramePoolTests {
    private final class Buffer: Sendable {}

    private var pool = FramePool<Int, Buffer>(idleFrames: 2)

    @Test func eachUseOfAFrameGetsItsOwnElementAndTheNextFrameTheSameOnes() throws {
        let first = try pool.lend(0, Buffer.init)
        let second = try pool.lend(0, Buffer.init)
        let other = try pool.lend(1, Buffer.init)
        #expect(first !== second)
        #expect(throws: RenderingError.cancelled) { try self.pool.lend(0) { () throws(RenderingError) in throw .cancelled } }
        pool.beginFrame()
        #expect(try pool.lend(0, Buffer.init) === first)
        #expect(try pool.lend(1, Buffer.init) === other)
        #expect(try pool.lend(0, Buffer.init) === second)
        #expect(try pool.lend(0, Buffer.init) !== second)
        #expect(pool.elements.count == 4)
    }

    @Test func returningTheFirstLoanKeepsTheLastOneReachableByIdentity() throws {
        let first = try pool.lend(0, Buffer.init)
        let middle = try pool.lend(0, Buffer.init)
        let last = try pool.lend(0, Buffer.init)
        pool.giveBack(first)
        pool.giveBack(last)
        pool.giveBack(last)
        #expect(pool.lent.map(ObjectIdentifier.init) == [ObjectIdentifier(middle)])
        #expect(try pool.lend(0, Buffer.init) === last)
        #expect(try pool.lend(0, Buffer.init) === first)
    }

    @Test func aRefusedFrameTakesBackWhatItMadeAndLeavesTheRest() throws {
        let held = try pool.lend(0, Buffer.init)
        pool.beginFrame()
        #expect(try pool.lend(0, Buffer.init) === held)
        #expect(try pool.lend(0, Buffer.init) !== held)
        pool.discardFrame()
        #expect(pool.elements.map(ObjectIdentifier.init) == [ObjectIdentifier(held)])
    }

    @Test func anElementGoesOnceItStoodUnusedForLongerThanItsPoolKeepsIt() throws {
        let held = try pool.lend(0, Buffer.init)
        weak let idle = try pool.lend(0, Buffer.init)
        pool.beginFrame(after: 2)
        #expect(idle != nil)
        #expect(try pool.lend(0, Buffer.init) === held)
        pool.beginFrame()
        #expect(idle == nil)
        #expect(try pool.lend(0, Buffer.init) === held)
    }
}
