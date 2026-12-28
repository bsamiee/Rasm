internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Lender {
    private var pool = FramePool<String, Int>(idleFrames: 2)
    private var made = 0

    var held: [Int] { pool.elements.sorted() }

    func lend(_ key: String = "slab", shared: Bool = false) throws(RenderingError) -> Int {
        try pool.lend(key, shared: shared) { () throws(RenderingError) in
            made += 1
            return made
        }
    }

    func refuse() throws(RenderingError) { _ = try pool.lend("slab") { () throws(RenderingError) in throw .cancelled } }

    func beginFrame() { pool.beginFrame() }

    func discardFrame() { pool.discardFrame() }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FramePoolTests {
    @Test func eachUseOfAFrameGetsItsOwnElementAndTheNextFrameTheSameOnes() throws {
        let lender = Lender()
        #expect(try [lender.lend(), lender.lend(), lender.lend("table")] == [1, 2, 3])
        #expect(throws: RenderingError.cancelled) { try lender.refuse() }
        lender.beginFrame()
        #expect(try [lender.lend(), lender.lend("table"), lender.lend(), lender.lend()] == [1, 3, 2, 4])
    }

    @Test func aSharedElementIsLentToEveryUseOfItsFrame() throws {
        let lender = Lender()
        #expect(try [lender.lend(shared: true), lender.lend(shared: true)] == [1, 1])
        lender.beginFrame()
        #expect(try lender.lend(shared: true) == 1)
    }

    @Test func aRefusedFrameTakesBackWhatItMadeAndLeavesTheRest() throws {
        let lender = Lender()
        _ = try lender.lend()
        lender.beginFrame()
        #expect(try [lender.lend(), lender.lend()] == [1, 2])
        lender.discardFrame()
        #expect(lender.held == [1])
    }

    @Test func anElementGoesOnceItStoodUnusedForLongerThanItsPoolKeepsIt() throws {
        let lender = Lender()
        _ = try [lender.lend(), lender.lend()]
        let held = try (0..<5).map { _ in
            lender.beginFrame()
            _ = try lender.lend()
            return lender.held
        }
        #expect(held == [[1, 2], [1, 2], [1], [1], [1]])
    }
}
