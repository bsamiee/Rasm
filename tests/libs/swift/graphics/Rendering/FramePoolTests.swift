internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

final class FramePoolTests {
    private var pool = FramePool<Int, Int>(idleFrames: 2)
    private var made = 0

    private func lend(_ keys: Int...) throws(RenderingError) -> [Int] {
        try keys.map { key throws(RenderingError) in
            try pool.lend(key) { () throws(RenderingError) in
                made += 1
                return made
            }
        }
    }

    @Test func eachUseOfAFrameGetsItsOwnElementAndTheNextFrameTheSameOnes() throws {
        #expect(try lend(0, 0, 1) == [1, 2, 3])
        #expect(throws: RenderingError.cancelled) { try self.pool.lend(0) { () throws(RenderingError) in throw .cancelled } }
        pool.beginFrame()
        #expect(try lend(0, 1, 0, 0) == [1, 3, 2, 4])
    }

    @Test func aRefusedFrameTakesBackWhatItMadeAndLeavesTheRest() throws {
        _ = try lend(0)
        pool.beginFrame()
        #expect(try lend(0, 0) == [1, 2])
        pool.discardFrame()
        #expect(pool.elements.sorted() == [1])
    }

    @Test func anElementGoesOnceItStoodUnusedForLongerThanItsPoolKeepsIt() throws {
        _ = try lend(0, 0)
        let held = try (0..<5).map { _ in
            pool.beginFrame()
            _ = try lend(0)
            return pool.elements.sorted()
        }
        #expect(held == [[1, 2], [1, 2], [1], [1], [1]])
    }
}
