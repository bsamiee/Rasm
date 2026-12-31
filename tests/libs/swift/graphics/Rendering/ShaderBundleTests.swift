internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct ShaderBundleTests {
    private static let (host, other) = ("layout_00a12f3c44b59d10", "layout_5890763cd4907746")

    @Test(
        arguments: [
            (0x00a1_2f3c_44b5_9d10, ["blur", host, other], nil), (0x00a1_2f3c_44b5_9d10, ["blur", host], nil), (0x00a1_2f3c_44b5_9d10, ["blur"], .shaderLayout(host: host, library: [])),
            (0x00a1_2f3c_44b5_9d10, ["blur", other], .shaderLayout(host: host, library: [other])), (nil, ["blur"], nil), (nil, ["blur", other], .shaderLayout(host: nil, library: [other]))
        ] as [(UInt64?, [String], RenderingError.Requirement?)]) func acceptsOnlyALibraryCompiledFromTheHeadersOfItsHost(_ digest: UInt64?, _ names: [String], _ refusal: RenderingError.Requirement?)
    { #expect(ShaderBundle.refusal(of: names, for: digest) == refusal) }
}
