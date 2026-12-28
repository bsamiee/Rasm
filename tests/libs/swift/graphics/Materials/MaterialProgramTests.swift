internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import Testing

@testable internal import Materials

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialRefusalTests {
    @Test(arguments: ["formed[1].veins[0]", nil]) func aRefusalComesBackFromTheErrorThatCarriesIt(place: String?) {
        let refusal = MaterialRefusal(status: .invalid, place: place, message: "A vein is wider than its slab")
        #expect(RenderingError.renderFailed(refusal as NSError).materialRefusal == refusal)
        #expect(RenderingError.renderStalled(refusal as NSError).materialRefusal == refusal)
    }

    @Test(arguments: [RenderingError.renderFailed(nil), .renderFailed(CocoaError(.fileNoSuchFile) as NSError), .cancelled]) func otherErrorsCarryNone(error: RenderingError) {
        #expect(error.materialRefusal == nil)
    }
}
