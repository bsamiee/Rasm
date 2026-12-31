internal import CustomDump
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import Rendering
internal import ShadingLayout
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct LensTests {
    @Test(arguments: [UInt32(1), 2]) func onlyTheDeclaredFacesContributeToALens(count: UInt32) throws {
        let empty = imaging_lens_prescription()
        var lens = empty
        lens.faces.0.coating.index = 1.25
        lens.faces.1.coating.index = 1.75
        lens.faces.1.index = -2
        expectNoDifference(lens, empty)
        expectNoDifference(lens.version, empty.version)
        #expect(lens.refusals.isEmpty)
        expectNoDifference(try JSONEncoder().encode(lens), Data("{}".utf8))

        lens.count = count
        let refusals = lens.refusals
        expectNoDifference(refusals.map(\.place), (0..<count).map { "imaging_lens_prescription.faces[\($0)].index" })
        expectNoDifference(refusals.map(\.value), count == 1 ? [0] : [0, -2])
        let held = lens.held
        expectNoDifference(held.faces.0.index, 1)
        #expect(held.refusals.isEmpty)
        let read = try JSONDecoder().decode(imaging_lens_prescription.self, from: JSONEncoder().encode(held))
        expectNoDifference(read, held)
        expectNoDifference(read.count, count)
        expectNoDifference(read.faces.0.coating.index, 1.25)
        expectNoDifference(read.faces.1.index, count == 1 ? 0 : 1)
        expectNoDifference(read.faces.1.coating.index, count == 1 ? 0 : 1.75)
    }
}
