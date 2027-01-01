internal import Imaging
internal import ImagingLayout
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageNetworkTests {
    private let first = ImageNetwork.Layer(shape: .products(of: 1, into: 1, hidden: 0, side: 1), weights: Array(repeating: 0, count: 1_056))

    @Test(
        arguments: [
            (0, 0, false), (1, 7, false), (2, 14, false), (3, 21, false), (4, 36, false), (31, 992, false), (32, 1_056, true), (33, 1_122, false), (63, 4_032, false), (64, 4_160, true),
            (65, 4_290, false)
        ], [false, true]) func oneProductNeedsASupportedWidth(dimensions: (width: Int, count: Int, accepted: Bool), weighing: Bool)
    {
        let (width, count, accepted) = dimensions
        let shape = imaging_neural_layer.products(of: 0, into: 1, width: width, hidden: 0, side: 1)
        let layer = ImageNetwork.Layer(shape: weighing ? shape.weighingNeighborhood : shape, weights: Array(repeating: 1, count: count))
        expectPlan(for: layer, accepted: accepted)
    }

    @Test(arguments: [(32, 1_056), (64, 4_160)], [-1, 0, 1]) func everyRowAndBiasMustBePresentAndFinite(dimensions: (width: Int, count: Int), extra: Int) {
        let shape = imaging_neural_layer.products(of: 0, into: 1, width: dimensions.width, hidden: 0, side: 1)
        let values = Array(repeating: Float(1), count: dimensions.count + extra - 1) + [extra == 0 ? .infinity : 1]
        expectPlan(for: .init(shape: shape, weights: values), accepted: false)
    }

    private func expectPlan(for layer: ImageNetwork.Layer, accepted: Bool, at location: SourceLocation = #Testing::sourceLocation) {
        do throws(RenderingError) {
            _ = try ImageNetwork(layers: [first, layer]).plan(from: [], into: [])
            #expect(accepted, sourceLocation: location)
        } catch {
            #expect(!accepted, sourceLocation: location)
            #expect(error.refusal?.reason == .unfit, sourceLocation: location)
            #expect(error.refusal?.place == "layers[1]", sourceLocation: location)
        }
    }
}
