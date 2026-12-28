using System.Drawing;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PictureTests {

    // --- [GRADES]

    [Fact]
    public void ACompleteOrderedDitherTileConservesMeanLightAtEveryRepresentableCoverage() {
        PixelExtent extent = PixelExtent.Validated(8, 8 * 65).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(new Vector3(p.Y / 8 / 64f), 1f));
        QuantizationScheme.Uniform screen = new(Quantizer.Validated(2).ThrowIfFail(), Dither.Bayer8, 1f);
        PixelFrame frame = TestHost.Renderer.Rendered(new Picture.Quantized(TextureSamples.Pass(source, extent), screen), extent).Run();

        Vector4[] pixels = [.. frame.View.Span];
        Assert.All(pixels.Chunk(64), static (tile, lit) => {
            Assert.All(tile, static pixel => Assert.True(pixel == Vector4.One || pixel == Vector4.UnitW));
            Assert.Equal(lit, tile.Count(static pixel => pixel == Vector4.One));
        });
    }

    [Fact]
    public void TheColorsOfAGraphKeepTheOrderAndShareOfItsGradesAndTheExposureAKindAdds() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture input = TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f), new(0.125f, 0.375f, 2f, 1f)], extent);
        EffectKind<SceneExposure> brighter = EffectKind.Of<SceneExposure>("brighter", EffectStage.SceneLight, EffectFamily.Grading) with { Exposure = 1f };
        EffectGraph graph = EffectChain.Validated([
            EffectSamples.Entry<GradingPrimary>(new GradingPrimary.Linear { Offset = GradingRgbm.Zero with { Master = -0.125f } }) with { Mix = 0.5f },
            EffectSamples.Entry(brighter, new SceneExposure(1f)),
        ]).ThrowIfFail().Graph(new Picture.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = TestHost.Renderer.Rendered(graph.Colored(input), extent).Run();

        Expect.Close([new(0.75f, 1.75f, 3.75f, 1f), new(0.25f, 1.25f, 7.75f, 1f)], graded.View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void AReopenedReplacementKeepsTheLocalSelectionAndScreensBeforeTheFollowingExposure() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Effect held = EffectSamples.Entry(new SceneExposure(2f)) with { Mix = 0.5f, Where = new CoverageSource.Subject() };
        Effect replacement = EffectSamples.Entry(new SceneExposure(-1f)) with { Blend = BlendingMode.Screen, Where = Coverage.Highlights };
        EffectChain edited = EffectChain.Validated([held, EffectSamples.Entry(new SceneExposure(-1f))]).ThrowIfFail()
            .Applied(new EffectEdit.Replace(replacement.Replacing(held))).ThrowIfFail();
        EffectChain opened = Assert.IsType<EffectChain>(JsonSerializer.SerializeToElement(edited, EffectCatalog.Standard.Info).Deserialize(EffectCatalog.Standard.Info));
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(TextureSamples.Pass([Vector4.One, Vector4.UnitW], extent)) };
        Picture gray = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, new Vector4(new Vector3(0.5f), 1f)), extent);

        PixelFrame output = TestHost.Renderer.Rendered(opened.Graph(gray, context, EffectFiles.Create()).Run().Root, extent).Run();

        float screened = float.Sqrt(1.5f * 1.5f + 1.25f * 1.25f - 1f) - 1f;
        Expect.Close([new(new Vector3((0.5f + screened) / 4f), 1f), new(new Vector3(0.25f), 1f)], output.View.Span.GetRowSpan(0), 1e-6f);
    }

    // --- [PLACES]

    [Fact]
    public void ASmallMatteAndItsOppositeShareTheLightAnExposureAddsThroughAnOffCenterCrop() {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        PixelExtent grid = PixelExtent.Validated(8, 4).ThrowIfFail();
        Picture matte = TextureSamples.Pass(PixelSamples.Create(grid.Width, grid.Height, static p => new Vector4(new Vector3((p.X + 0.5f) / 32f + 0.75f * (p.Y + 0.5f) / 4f), 1f)), grid);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };

        Expect.Close(Inside(static share => 1f + share), Exposed(inverted: false), 1e-3f);
        Expect.Close(Inside(static share => 2f - share), Exposed(inverted: true), 1e-3f);

        Vector4[] Exposed(bool inverted) {
            Coverage area = new(new CoverageLayer(new CoverageSource.Subject()) { Inverted = inverted });
            EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(1f)) with { Where = area }]).ThrowIfFail();
            Picture white = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.One), extent);
            Picture graded = chain.Graph(white, context, EffectFiles.Create()).Run().Root;
            return [.. TestHost.Renderer.Rendered(new Picture.Filtered(graded, new ImageFilter.Crop(new Rectangle(2, 3, 28, 10)))).Run().View.Span];
        }

        static Vector4[] Inside(Func<float, float> light)
            => PixelSamples.Create(28, 10, p => new Vector4(new Vector3(light((p.X + 2.5f) / 128f + 0.75f * (p.Y + 3.5f) / 16f)), 1f));
    }

    [Fact]
    public void ALocallyReversedWarpMovesOneImpulseInEachDirectionWithoutGhosts() {
        PixelExtent extent = PixelExtent.Validated(32, 3).ThrowIfFail();
        Picture input = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => p.X is 16 ? Vector4.One : Vector4.UnitW), extent);
        Picture share = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => new Vector4(new Vector3(p.Y / 2f), 1f)), extent);
        WarpMap.Homography shift = new(Matrix3x2.CreateTranslation(8f, 0f)) { Share = new VaryingNumber(0.5f, -1f, Some(share)) };
        Picture moved = input.Through(new Warp(shift) { Sampler = new(Sampling.Nearest, WrapMode.Clamp, WrapMode.Clamp) });
        PixelFrame image = TestHost.Renderer.Rendered(moved, extent).Run();

        Vector4[] expected = PixelSamples.Create(32, 3, static p => p.X == 20 - 4 * p.Y ? Vector4.One : Vector4.UnitW);
        Vector4[] actual = [.. image.View.Span];
        Assert.Equal(expected, actual);
    }

    // --- [DIFFERENCES]

    [Fact]
    public void DifferenceMeasuresStraightColorBeforeApplyingItsOwnOpacity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, new Vector4(0.25f, 0.25f, 0.25f, 0.5f)), extent);
        Picture source = TextureSamples.Pass([new(0.125f), new(0.15625f, 0.09375f, 0.125f, 0.25f), new(1f, 0f, 0.5f, 1f), new(0.125f, 0.125f, 0.125f, 0.25f)], extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(reference), DifferenceGain.Fixed(2f)) { Alpha = new DifferenceAlpha(0.25f, 0.75f, 1f) };

        Vector4[] output = [.. TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run().View.Span];

        Vector4[] expected = [new(0.75f, 0.75f, 0.75f, 0.75f), new(0.375f, 0.125f, 0.25f, 0.5f), new(0.75f, 0f, 0.375f, 0.75f), new(0.125f, 0.125f, 0.125f, 0.25f)];
        Assert.Equal(expected, output);
    }

    [Fact]
    public void ScaledDifferenceIgnoresAnOutlierWhenSettingItsGain() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        Picture black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Picture source = TextureSamples.Pass(PixelSamples.Create(8, 1, static p => p.X is 7 ? Vector4.One : new Vector4(0.0625f, 0f, 0f, 1f)), extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(black) { Quantile = Fraction.Half }, new DifferenceGain(1f, 8f) { Target = 0.25f });
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(Vector4.One, result.View.Span[0, 7]);
    }

    [Theory]
    [InlineData(0.0625f, 0.15625f, 1f, 8f, 0f, 0.625f)]
    [InlineData(0.0625f, 0.21875f, 1f, 8f, 0f, 0.75f)]
    [InlineData(0.03125f, 0.5f, 1f, 6f, 0f, 0.6875f)]
    [InlineData(0.125f, 0.0625f, 2f, 6f, 0f, 0.75f)]
    [InlineData(0.0625f, 0.25f, 1f, 8f, 0.125f, 0.625f)]
    public void AutomaticDifferenceGainRoundsHalfwayToEvenAndStaysInsideItsLimits(float delta, float target, float low, float high, float floor, float red) {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        Picture source = TextureSamples.Pass([new(delta, 0f, 0f, 1f), new(0f, delta, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(black), new DifferenceGain(low, high) { Target = target, Floor = floor });

        Vector4[] result = [.. TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run().View.Span];

        Vector4[] expected = [new(red, 0.5f, 0.5f, 1f), new(0.5f, red, 0.5f, 1f)];
        Assert.Equal(expected, result);
    }

    // --- [LEVELS]

    [Fact]
    public void ContourLinesTakeOppositeInksAroundAWiderZeroLineOnMiddleGrayAndHatchOnlyAboveTheBurnStop() {
        PixelExtent extent = PixelExtent.Validated(25, 5).ThrowIfFail();
        Picture light = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p =>
            new Vector4(new Vector3(0.18f * float.Exp2((p.X - 12) / 4f)), 1f)), extent);
        Picture black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Vector4 red = new(1f, 0f, 0f, 1f);
        Vector4 blue = new(0f, 0f, 1f, 1f);
        SignalLight warm = new(red, ColorTransform.Of([]));
        SignalLight cold = new(blue, ColorTransform.Of([]));
        PositionalOperation.Overlay lines = new(light, cold, Gamut.StandardRgb) {
            Reference = Metering.MiddleGray, Spacing = 2f, Above = warm, OriginWidth = 2f, Hatch = new OverlayHatch(warm, 2.6f, 6f, 0.5f),
        };
        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Positional(black, lines), extent).Run();

        Vector4[] expected = PixelSamples.Create(extent.Width, 1, p => p.X switch {
            4 or 12 => blue,
            11 or 13 => new Vector4(0f, 0f, 0.5f, 1f),
            20 => red,
            23 => new Vector4(0.5f, 0f, 0f, 1f),
            _ => Vector4.UnitW,
        });
        Expect.Close(expected, image.View.Span.GetRowSpan(2), 1e-5f);
    }
}
