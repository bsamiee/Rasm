internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import Testing

@testable internal import Materials

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialRefusalTests {
    private static let message = "formed[1].veins[0] is 0.4, outside 0.001 to 0.2"
    private static let failure = [NSLocalizedDescriptionKey: message]

    @Test(arguments: [
        (material_status.invalid, material_refusal.outside, "formed[1].veins[0]", RenderingError.refused(.init(.outside(0.001...0.2), at: "formed[1].veins[0]", stating: message))),
        (.unsupported, .none, "", .refused(.init(.unsupported, stating: message))),
        (.interrupted, .none, "", .renderFailed(NSError(domain: "Materials", code: Int(material_status.interrupted.rawValue), userInfo: failure))),
        (.stalled, .none, "", .renderStalled(NSError(domain: "Materials", code: Int(material_status.stalled.rawValue), userInfo: failure))),
        (.cancelled, .none, "", .cancelled)
    ]) func aNativeErrorIsARefusalWhereTheCallerCanAnswerIt(status: material_status, refusal: material_refusal, place: String, expected: RenderingError) {
        let read = unsafe Self.message.withCString { message in
            unsafe place.withCString { place in
                unsafe RenderingError(status, material_error(status: status, refusal: refusal, message: message, place: place, least: 0.001, most: 0.2))
            }
        }
        #expect(read == expected)
    }
}
