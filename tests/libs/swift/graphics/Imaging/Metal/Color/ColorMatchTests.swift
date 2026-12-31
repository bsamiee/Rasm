internal import Imaging
internal import ImagingLayout
internal import Rendering
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let (mostRegions, mostReferences) = (Int(imaging_match_regions), Int(imaging_match_references))
private let mostAnchors = Int(imaging_color_moves_limit.rows.rawValue)

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorMatchTests {
    @Test(
        arguments: [
            (Array(repeating: 1, count: mostRegions), 0, false, nil), (Array(repeating: 1, count: mostRegions + 1), 0, false, .unmet(.capacity(mostRegions + 1, limit: mostRegions))),
            ([], 0, false, .unmet(.capacity(0, limit: mostRegions))), ([mostReferences - 1, 1], 0, false, nil),
            ([mostReferences, 1], 0, false, .unmet(.capacity(mostReferences + 1, limit: mostReferences))), ([1, 1], mostAnchors, false, nil),
            ([1, 1], mostAnchors + 1, false, .unmet(.capacity(mostAnchors + 1, limit: mostAnchors))), ([1, 0], 0, false, .unmet(.requiredInput)), ([1, 0], 0, true, nil)
        ] as [([Int], Int, Bool, RenderingError?)]) func aMatchTakesSoManyRegionsAndReferencesInAllAndSoManyAnchorsInEach(references: [Int], anchors: Int, isTabled: Bool, refusal: RenderingError?)
    {
        let regions = references.map { count in
            ColorMatch.Region(references: Array(repeating: .init(picture: .content), count: count), anchors: Array(repeating: imaging_color_move(), count: anchors), table: isTabled ? .content : nil)
        }
        let refused: RenderingError? =
            switch Result(catching: ColorMatch(regions: regions).requireRegions) {
            case .success: nil
            case .failure(let error): error
            }
        #expect(refused == refusal)
    }
}
