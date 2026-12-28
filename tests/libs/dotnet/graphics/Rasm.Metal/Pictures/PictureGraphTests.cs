using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Pictures;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PictureGraphTests {
    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsProceduralChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Picture invalid = new Picture.Generated(extent, new ProceduralField.Noise(NoiseSource.Default, Matrix3x2.Identity, double.NaN, default));
        Picture composited = BlendingMode.Add.Composite(new Picture.Frame(), invalid, 1f, []);

        Expect.FailedReason(TestHost.Renderer.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsWarpedChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Picture frame = new Picture.Frame();
        Picture invalid = frame.Through(new Warp(new WarpMap.Drawn(new Turbulence { Noise = NoiseSource.Default, Amount = Vector2.One }, Time: double.NaN)));
        Picture composited = BlendingMode.Add.Composite(frame, invalid, 1f, []);

        Expect.FailedReason(TestHost.Renderer.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void FusedNonlinearGradingRespectsCoverageAndPreservesZeroAlphaEmission() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([
            new(2f, 0.5f, 0.25f, 0f),
            new(0.25f, 0.5f, 0.125f, 0.5f),
            new(0.125f, 0.0625f, 0.25f, 0.25f),
            new(0.25f, 0.5f, 0.75f, 1f),
        ], extent);
        Picture graded = new Picture.Point(source, new ColorTransform.Exponent(ExponentStyle.Basic, new(2f)));
        Picture pass = new Picture.Positional(graded, new PositionalOperation.Alpha(AlphaConvention.Straight));

        PixelFrame rendered = TestHost.Renderer.Rendered(pass, extent).Run();

        Expect.Close([new Vector4(4f, 0.25f, 0.0625f, 0f), new Vector4(0.25f, 1f, 0.0625f, 0.5f),
            new Vector4(0.25f, 0.0625f, 1f, 0.25f), new Vector4(0.0625f, 0.25f, 0.5625f, 1f)],
            [.. rendered.View.Span], 1e-5f);
    }

    [Fact]
    public void RenderedPixelsReadTheRequestedGuideInsteadOfTheFrameOrAnotherGuide() {
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        PixelFrame color = PixelFrame.Row([Vector4.One, Vector4.One], colors).ThrowIfFail();
        PixelFrame albedo = PixelFrame.Row([new(0.25f, 0.5f, 0.125f, 1f), new(0.125f, 0f, 1f, 1f)], colors).ThrowIfFail();
        FramePixels supplied = new(color.Extent) {
            Frame = Some(color),
            Guides = HashMap((PlaneRole.Albedo, albedo), (PlaneRole.Normal, color)),
        };
        Picture pass = new Picture.Guide(PlaneRole.Albedo).Exposed(1f);

        PixelFrame rendered = TestHost.Renderer.Rendered(pass, supplied).Run();

        Expect.Close([new Vector4(0.5f, 1f, 0.25f, 1f), new Vector4(0.25f, 0f, 2f, 1f)], [.. rendered.View.Span], 1e-5f);
    }

    [Fact]
    public void RenderedPixelsReportAMissingRequiredGuideEvenWithColorAndAnotherGuide() {
        PixelFrame pixels = PixelFrame.Row([Vector4.One, Vector4.UnitW], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        FramePixels supplied = new(pixels.Extent) {
            Frame = Some(pixels),
            Guides = HashMap((PlaneRole.Normal, pixels)),
        };

        Expect.FailedReason(TestHost.Renderer.Rendered(new Picture.Guide(PlaneRole.Albedo), supplied).RunSafe(), MetalReason.Missing);
    }

    [Fact]
    public void RenderedPixelsRefuseADeclaredExtentThatDiffersFromTheRoot() {
        PixelExtent declared = PixelExtent.Validated(2, 3).ThrowIfFail();
        PixelExtent actual = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] texels = PixelSamples.Create(actual.Width, actual.Height, static sample => new Vector4(sample.X, sample.Y, 1f, 1f));

        Expect.FailedReason(TestHost.Renderer.Rendered(TextureSamples.Pass(texels, actual), declared).RunSafe(), MetalReason.Mismatch);
    }

    [Fact]
    public void APictureThatNeedsADenoiserNamesTheEffectBeforeItIsDrawn() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Picture picture = new Picture.Denoised(TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.One), extent),
            new DenoiseFilter<Picture>(DenoiseKind.Lightmap, DenoiseQuality.Fast));

        Fault<MetalReason> refusal = Expect.FailedReason(TestHost.Renderer.Rendered(picture, extent).RunSafe(), MetalReason.NoDenoiser);

        Assert.Equal(nameof(Denoise), refusal.Subject);
        Assert.False(MetalRenderer.Default.Run().Support.Denoising);
    }
}
