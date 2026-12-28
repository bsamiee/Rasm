using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LutBakingTests {
    private static readonly ColorEncoding s_linear = new(Gamut.StandardRgb, new Transfer.Linear());

    public static TheoryData<int, ImagingReason> RefusedSizes { get; } = new() {
        { 1, ImagingReason.Range },
        { 646, ImagingReason.Oversize },
        { int.MaxValue, ImagingReason.Oversize },
    };

    [Theory]
    [MemberData(nameof(RefusedSizes), DisableDiscoveryEnumeration = true)]
    public void ACubeOfOneNodeOrOneLargerThanATextureIsRefused(int size, ImagingReason reason)
        => _ = Expect.FailedReason(LutSpace.Of(s_linear).Baked(TestHost.Renderer, size, static pass => pass, s_linear.Gamut, s_linear).RunSafe(), reason);

    [Fact]
    public void ABakedGradeKeepsLightOverTheRangeOfItsLatticeAcrossTheRowsItFoldsInto() {
        LutSpace shaped = new(s_linear, new ColorTransform.Affine(Matrix4x4.CreateScale(0.25f)), new ColorTransform.Affine(Matrix4x4.CreateScale(4f)));
        ColorTransform grade = new ColorTransform.Affine(Matrix4x4.CreateScale(0.5f, 0.25f, 0.75f) with { Translation = new(0.125f, 0f, -0.0625f) });
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();

        ColorTransform baked = shaped.Baked(TestHost.Renderer, 33, pass => new Picture.Transformed(pass, grade), s_linear.Gamut, s_linear).Run();
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Transformed(TextureSamples.Pass([new(0.125f, 3f, 1.5f, 1f), new(2.5f, 0.25f, 3.5f, 1f)], extent), baked), extent).Run();

        Expect.Close([new Vector4(0.1875f, 0.75f, 1.0625f, 1f), new Vector4(1.375f, 0.0625f, 2.5625f, 1f)], result.View.Span.GetRowSpan(0), 1e-5f);
    }
}
