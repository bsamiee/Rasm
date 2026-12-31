internal import CustomDump
internal import Imaging
internal import ImagingLayout
internal import ParametersLayout
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RepairTests {
    private let donors = (1...3).map { index in imaging_repair_donor(.recorded, offset: SIMD2(Float(index), 0)) }

    @Test func aRepairThatSearchesTakesOneDonorLess() {
        #expect(throws: RenderingError.unmet(.capacity(3, limit: 2))) { try imaging_picture_repair(matching: nil).taking(donors) }
        #expect(throws: RenderingError.unmet(.capacity(2, limit: 1))) { try imaging_picture_repair(matching: .init(within: 22)).taking(Array(donors.prefix(2))) }
    }

    @Test func theDonorsARepairTakesReplaceItsEarlierOnes() throws {
        let repair = try imaging_picture_repair(matching: nil).taking(Array(donors.prefix(2))).taking([donors[2]]).repair
        expectNoDifference([repair.donor.0.offset.x, repair.donor.1.offset.x], [3, 0])
        expectNoDifference(repair.donors, 1)
    }
}
