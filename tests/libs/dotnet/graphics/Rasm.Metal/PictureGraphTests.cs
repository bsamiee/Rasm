using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PictureGraphTests(TestHost host) {
    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsProceduralChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass invalid = new PixelPass.Generated(extent, new ProceduralField.Noise(NoiseSource.Default, Matrix3x2.Identity, double.NaN, default));
        PixelPass composited = BlendingMode.Add.Composite(new PixelPass.Frame(), invalid, 1f, []);

        Expect.FailedReason(MetalRenderer.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsWarpedChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass frame = new PixelPass.Frame();
        PixelPass invalid = frame.Through(new CoordinateMap.Displacement(
            new Displacement.Turbulence(NoiseSource.Default, Vector2.One, double.NaN, default), Vector2.Zero, Sampling.Nearest, (WrapMode.Clamp, WrapMode.Clamp)));
        PixelPass composited = BlendingMode.Add.Composite(frame, invalid, 1f, []);

        Expect.FailedReason(MetalRenderer.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void FusedNonlinearGradingRespectsCoverageAndPreservesZeroAlphaEmission() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([
            new(2f, 0.5f, 0.25f, 0f),
            new(0.25f, 0.5f, 0.125f, 0.5f),
            new(0.125f, 0.0625f, 0.25f, 0.25f),
            new(0.25f, 0.5f, 0.75f, 1f),
        ], extent);
        PixelPass graded = new PixelPass.Point(source, new ColorTransform.Exponent(ExponentStyle.BasicFwd, new(2f), Vector3.Zero));
        PixelPass pass = new PixelPass.Positional(graded, new PositionalOperation.Unpremultiply());

        PixelFrame rendered = MetalRenderer.Rendered(pass, extent).Run();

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
            Guides = HashMap((GuideRole.Albedo, albedo), (GuideRole.Normal, color)),
        };
        PixelPass pass = new PixelPass.Guide(GuideRole.Albedo).Exposed(1f);

        PixelFrame rendered = MetalRenderer.Rendered(pass, supplied).Run();

        Expect.Close([new Vector4(0.5f, 1f, 0.25f, 1f), new Vector4(0.25f, 0f, 2f, 1f)], [.. rendered.View.Span], 1e-5f);
    }

    [Fact]
    public void RenderedPixelsReportAMissingRequiredGuideEvenWithColorAndAnotherGuide() {
        PixelFrame pixels = PixelFrame.Row([Vector4.One, Vector4.UnitW], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        FramePixels supplied = new(pixels.Extent) {
            Frame = Some(pixels),
            Guides = HashMap((GuideRole.Normal, pixels)),
        };

        Expect.FailedReason(MetalRenderer.Rendered(new PixelPass.Guide(GuideRole.Albedo), supplied).RunSafe(), MetalReason.Missing);
    }

    [Fact]
    public void RenderedPixelsRefuseADeclaredExtentThatDiffersFromTheRoot() {
        PixelExtent declared = PixelExtent.Validated(2, 3).ThrowIfFail();
        PixelExtent actual = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] texels = PixelSamples.Create(actual.Width, actual.Height, static sample => new Vector4(sample.X, sample.Y, 1f, 1f));

        Expect.FailedReason(MetalRenderer.Rendered(TextureSamples.Pass(texels, actual), declared).RunSafe(), MetalReason.Mismatch);
    }

    [Fact]
    public void RewritingTheSameTextureRefreshesItsDenoisedPixelsWithoutAContentHint() {
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4[] first = PixelSamples.Create(extent.Width, extent.Height, new Vector4(0.5f, 0.375f, 0.25f, 1f));
        PixelFrame replacement = new(default, extent, extent, colors,
            PixelSamples.Fill(extent.Width, extent.Height, new Vector4(0.125f, 0.75f, 0.5f, 1f)));
        PixelPass pass = new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        PixelPass reference = new PixelPass.Denoised(PixelPass.Of(replacement), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        Vector4[] detached = [.. MetalRenderer.Rendered(reference, extent).Run().View.Span];
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, first);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[first.Length]);
        MetalRenderer renderer = MetalRenderer.For(host.Device).Run();
        FrameTextures supplied = new(input, output, []);
        using MPSCommandBuffer before = renderer.Encode(pass, supplied).Run();
        before.Commit();
        before.WaitUntilCompleted();
        int center = extent.Height / 2 * extent.Width + extent.Width / 2;
        Assert.True(Vector3.Distance(TextureSamples.Read(output)[center].AsVector3(), detached[center].AsVector3()) > 0.125f);

        _ = TexturePool.Written(input, replacement).ThrowIfFail();
        using MPSCommandBuffer after = renderer.Encode(pass, supplied).Run();
        after.Commit();
        after.WaitUntilCompleted();

        Expect.Close(detached, TextureSamples.Read(output), 1e-4f);
    }
}
