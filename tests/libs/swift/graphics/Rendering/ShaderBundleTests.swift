internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct ShaderBundleTests {
    private static let digest: UInt64 = 0x00a1_2f3c_44b5_9d10

    @Test func acceptsOnlyALibraryCompiledFromTheHeadersOfItsHost() {
        let stated = "layout_00a12f3c44b59d10"
        let libraries: [(names: [String], refusal: RenderingError.Requirement?)] = [
            (["blur", stated], nil), (["blur"], .shaderLayout(host: stated, library: [])), (["blur", "layout_5890763cd4907746"], .shaderLayout(host: stated, library: ["layout_5890763cd4907746"]))
        ]
        libraries.forEach { names, refusal in #expect(ShaderBundle.refusal(of: names, for: Self.digest) == refusal, "\(names)") }
    }

    @Test func asksForTheDigestOfALibraryThatHasOne() {
        #expect(ShaderBundle.refusal(of: ["blur"], for: nil) == nil)
        #expect(ShaderBundle.refusal(of: ["blur", "layout_5890763cd4907746"], for: nil) == .shaderLayout(host: nil, library: ["layout_5890763cd4907746"]))
    }
}
