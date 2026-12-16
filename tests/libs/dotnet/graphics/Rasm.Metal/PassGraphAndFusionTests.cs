using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class PassGraphAndFusionTests(TestHost host) {
    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsProceduralChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass invalid = new PixelPass.Generated(extent, new ProceduralField.Noise(NoiseSource.Default, Matrix3x2.Identity, double.NaN, default));
        PixelPass composited = BlendingMode.Add.Composite(new PixelPass.Frame(), invalid, 1f, []);

        Expect.FailedReason(PassEncoder.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void ACompositeReportsTheRangeFaultOfItsWarpedChild() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass frame = new PixelPass.Frame();
        PixelPass invalid = frame.Through(new CoordinateMap.Displacement(
            new Displacement.Turbulence(NoiseSource.Default, Vector2.One, double.NaN, default), Vector2.Zero, Sampling.Nearest, (WrapMode.Clamp, WrapMode.Clamp)));
        PixelPass composited = BlendingMode.Add.Composite(frame, invalid, 1f, []);

        Expect.FailedReason(PassEncoder.Rendered(composited, extent).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void FusedNonlinearGradingRespectsCoverageAndPreservesZeroAlphaEmission() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([
            new(2f, 0.5f, 0.25f, 0f),
            new(0.25f, 0.5f, 0.125f, 0.5f),
            new(0.125f, 0.0625f, 0.25f, 0.25f),
            new(0.25f, 0.5f, 0.75f, 1f),
        ], extent);
        PixelPass graded = new PixelPass.Point(source, new ColorTransform.Exponent(ExponentStyle.BasicFwd, new(2f), Vector3.Zero));
        PixelPass pass = new PixelPass.Positional(graded, new PositionalOperation.Unpremultiply());

        PixelFrame rendered = PassEncoder.Rendered(pass, extent).Run();

        Expect.Close([new Vector4(4f, 0.25f, 0.0625f, 0f), new Vector4(0.25f, 1f, 0.0625f, 0.5f),
            new Vector4(0.25f, 0.0625f, 1f, 0.25f), new Vector4(0.0625f, 0.25f, 0.5625f, 1f)],
            MemoryMarshal.Cast<float, Vector4>(rendered.Block), 1e-5f);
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

        PixelFrame rendered = PassEncoder.Rendered(pass, supplied).Run();

        Expect.Close([new Vector4(0.5f, 1f, 0.25f, 1f), new Vector4(0.25f, 0f, 2f, 1f)], MemoryMarshal.Cast<float, Vector4>(rendered.Block), 1e-5f);
    }

    [Fact]
    public void RenderedPixelsReportAMissingRequiredGuideEvenWithColorAndAnotherGuide() {
        PixelFrame pixels = PixelFrame.Row([Vector4.One, Vector4.UnitW], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        FramePixels supplied = new(pixels.Extent) {
            Frame = Some(pixels),
            Guides = HashMap((GuideRole.Normal, pixels)),
        };

        Expect.FailedReason(PassEncoder.Rendered(new PixelPass.Guide(GuideRole.Albedo), supplied).RunSafe(), MetalReason.Missing);
    }

    [Fact]
    public void RenderedPixelsRefuseADeclaredExtentThatDiffersFromTheRoot() {
        PixelExtent declared = PixelExtent.Validated(2, 3).ThrowIfFail();
        PixelExtent actual = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] texels = PixelSamples.Create(actual.Width, actual.Height, static sample => new Vector4(sample.X, sample.Y, 1f, 1f));

        Expect.FailedReason(PassEncoder.Rendered(PassEncoderTests.Data(texels, actual), declared).RunSafe(), MetalReason.Mismatch);
    }

    [Fact]
    public void RewritingTheSameTextureRefreshesItsDenoisedPixelsWithoutAContentHint() {
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4[] first = PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(0.5f, 0.375f, 0.25f, 1f));
        Vector4[] changed = PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(0.125f, 0.75f, 0.5f, 1f));
        PixelFrame replacement = new(default, extent, extent, colors, PixelSamples.Fill(changed));
        PixelPass pass = new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        PixelPass reference = new PixelPass.Denoised(PixelPass.Of(replacement), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        Vector4[] detached = MemoryMarshal.Cast<float, Vector4>(PassEncoder.Rendered(reference, extent).Run().Block).ToArray();
        using IMTLTexture input = PassEncoderTests.Texture(host.Device, extent, first);
        using IMTLTexture output = PassEncoderTests.Texture(host.Device, extent, new Vector4[first.Length]);
        PassEncoder encoder = PassEncoder.For(host.Device).Run();
        FrameTextures supplied = new(input, output, []);
        using MPSCommandBuffer before = encoder.Encode(pass, supplied).Run();
        before.Commit();
        before.WaitUntilCompleted();
        int center = extent.Height / 2 * extent.Width + extent.Width / 2;
        Assert.True(Vector3.Distance(PassEncoderTests.Read(output, extent)[center].AsVector3(), detached[center].AsVector3()) > 0.125f);

        _ = TexturePool.Written(input, replacement).ThrowIfFail();
        using MPSCommandBuffer after = encoder.Encode(pass, supplied).Run();
        after.Commit();
        after.WaitUntilCompleted();

        Expect.Close(detached, PassEncoderTests.Read(output, extent), 1e-4f);
    }
}
