internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameBucketTests {
    @Test func givesEachUseOfAFrameItsOwnElementAndTheNextFrameTheSameOnes() throws {
        var bucket = FrameBucket<Int>()
        var made = 0
        func acquire(in frame: UInt64) throws -> Int {
            try bucket.acquire(in: frame) { () throws(RenderingError) in
                made += 1
                return made
            }.element
        }
        #expect(try [acquire(in: 1), acquire(in: 1)] == [1, 2])
        #expect(try [acquire(in: 2), acquire(in: 2), acquire(in: 2)] == [1, 2, 3])
        #expect(throws: RenderingError.cancelled) { try bucket.acquire(in: 2) { () throws(RenderingError) in throw .cancelled } }
        #expect(try acquire(in: 3) == 1)
    }
}
