using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LutBakingTests {
    [Theory]
    [InlineData(646)]
    [InlineData(int.MaxValue)]
    public void BakingRefusesACubeWhoseNodesCannotFitInASingleTexture(int size) {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(LutSpace.Of(linear).Baked(TestHost.Renderer, size, static pass => pass, linear.Gamut, linear).RunSafe(), ImagingReason.Oversize);
    }

    [Fact]
    public void BakingRefusesALatticeWithOnlyOneNodePerChannel() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(LutSpace.Of(linear).Baked(TestHost.Renderer, 1, static pass => pass, linear.Gamut, linear).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void BakingAFoldedLatticePreservesItsInteriorSamplesAcrossTextureRows() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        Matrix4x4 grade = Matrix4x4.CreateScale(0.5f, 0.25f, 0.75f) with { Translation = new(0.125f, 0f, -0.0625f) };
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] samples = [new(0.375f, 0.625f, 0.125f, 1f), new(0.875f, 0.125f, 0.625f, 1f)];

        ColorTransform baked = LutSpace.Of(linear).Baked(TestHost.Renderer, 33, pass => new Picture.Point(pass, new ColorTransform.Affine(grade)), linear.Gamut, linear).Run();
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Point(TextureSamples.Pass(samples, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.3125f, 0.15625f, 0.03125f, 1f), new Vector4(0.5625f, 0.03125f, 0.40625f, 1f)], result.View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void BakingWithAShaperPreservesOverRangeLinearLightWhenEvaluated() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform shaper = new ColorTransform.Affine(Matrix4x4.CreateScale(0.25f));
        ColorTransform unshaper = new ColorTransform.Affine(Matrix4x4.CreateScale(4f));
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] source = [new(0.125f, 3f, 1.5f, 1f), new(2.5f, 0.25f, 3.5f, 1f)];

        ColorTransform baked = new LutSpace(linear, shaper, unshaper).Baked(TestHost.Renderer, 5, static pass => pass.Exposed(-1f), linear.Gamut, linear).Run();
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Point(TextureSamples.Pass(source, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.0625f, 1.5f, 0.75f, 1f), new Vector4(1.25f, 0.125f, 1.75f, 1f)], result.View.Span.GetRowSpan(0), 1e-5f);
    }
}
