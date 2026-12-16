using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CsCheck;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class PictureTests {
    [Fact]
    public void AQuarterResolutionMatteFollowsTheFrameThroughAnOffCentreCrop()
        => Gen.Int[2, 6].Select(Gen.Int[1, 4]).Sample(static sample => {
            int width = sample.Item1 * 8;
            int height = sample.Item2 * 8;
            PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
            PixelExtent grid = PixelExtent.Validated(width / 4, height / 4).ThrowIfFail();
            PixelPass matte = PassEncoderTests.Data([.. Enumerable.Range(0, grid.Width * grid.Height).Select(i =>
                new Vector4(new Vector3((i % grid.Width + 0.5f) / grid.Width), 1f))], grid);
            EffectKind<SceneExposure> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
            Effect<SceneExposure> grade = new(Guid.NewGuid(), kind, new SceneExposure(-2f)) { Where = new CoverageSource.Subject() };
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
            PixelPass input = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, width * height)], extent);
            EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail().Graph(input, context, EffectFiles.Create()).Run();
            Rectangle crop = new(3, 1, width - 5, height - 3);
            PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(graph.Root, new ImageFilter.Crop(crop)),
                PixelExtent.Validated(crop.Width, crop.Height).ThrowIfFail()).Run();

            Assert.All(MemoryMarshal.Cast<float, Vector4>(result.Block).ToArray(), (pixel, index) => {
                float share = (crop.Left + index % crop.Width + 0.5f) / width;
                Assert.Equal(1f - 0.75f * share, pixel.X, 0.001f);
                Assert.Equal(1f, pixel.W, 1e-5f);
            });
        }, iter: 12, threads: 1);

    [Fact]
    public void HalfAWarpMovesOneImpulseHalfwayWithoutGhosts()
        => Gen.Int[1, 6].Sample(static distance => {
            PixelExtent extent = PixelExtent.Validated(32, 1).ThrowIfFail();
            PixelPass input = PassEncoderTests.Data([.. Enumerable.Range(0, 32).Select(static x => x == 16 ? Vector4.One : Vector4.UnitW)], extent);
            CoordinateMap.Planar shift = new(Matrix3x2.CreateTranslation(2f * distance, 0f), Sampling.Nearest, (WrapMode.Clamp, WrapMode.Clamp));
            PixelPass.Warped moved = new(input, [new WarpSample(shift, Vector4.One)]) { Share = new VaryingNumber(0.5f) };
            PixelFrame image = PassEncoder.Rendered(moved, extent).Run();

            Assert.All(MemoryMarshal.Cast<float, Vector4>(image.Block).ToArray(), (pixel, x) =>
                Assert.Equal(x == 16 - distance ? Vector4.One : Vector4.UnitW, pixel));
        }, iter: 8, threads: 1);

    [Fact]
    public void AnEmptyMaskLeavesTransparentEmissionAndTranslucentColorIntact() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Vector4[] pixels = [new(3f, 2f, 1f, 0f), new(0.5f, 0.25f, 0.125f, 0.25f), Vector4.One];
        PixelPass input = PassEncoderTests.Data(pixels, extent);
        PixelPass mask = PassEncoderTests.Data([Vector4.UnitW, Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass graded = BlendingMode.Normal.Mixed(input, input.Exposed(2f), 1f,
            [new Mask(MaskOperation.Multiply, new MaskKey.Lightness(Gamut.StandardRgb), Some(mask), Inverted: false)]).IfNone(input);

        Assert.Equal(pixels, MemoryMarshal.Cast<float, Vector4>(PassEncoder.Rendered(graded, extent).Run().Block).ToArray());
    }

    [Fact]
    public void SubtractingBeforeMultiplyingChangesWhichLightSurvives() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelPass half = PassEncoderTests.Data([new Vector4(0.5f, 0.5f, 0.5f, 1f)], extent);
        PixelPass quarter = half.Exposed(-1f);
        MaskKey.Lightness key = new(Gamut.StandardRgb);
        PixelPass result = BlendingMode.Normal.Composite(half.Exposed(-1f), half.Exposed(1f), 1f, [
            new Mask(MaskOperation.Multiply, key, Some(half), false),
            new Mask(MaskOperation.Subtract, key, Some(quarter), false),
            new Mask(MaskOperation.Multiply, key, Some(half), false),
        ]);

        Assert.Equal(0.25f + 0.75f / 8f, PassEncoder.Rendered(result, extent).Run().View.Span[0, 0].X, 1e-5f);
    }

    [Fact]
    public void DifferenceMeasuresStraightColorBeforeApplyingItsOwnOpacity() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelPass reference = PassEncoderTests.Data([.. Enumerable.Repeat(new Vector4(0.25f, 0.25f, 0.25f, 0.5f), 3)], extent);
        PixelPass source = PassEncoderTests.Data([new(0.125f), new(0.15625f, 0.09375f, 0.125f, 0.25f), new(1f, 0f, 0.5f, 1f)], extent);
        PositionalOperation.Difference view = new(reference, new DifferenceGain.Fixed(2f), Alpha: Some(new DifferenceAlpha(0.25f, 0.75f, 1f)));
        PixelFrame output = PassEncoder.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.75f, 0.75f, 0.75f), output.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.375f, 0.125f, 0.25f, 0.5f), output.View.Span[0, 1]);
        Assert.Equal(new Vector4(0.75f, 0f, 0.375f, 0.75f), output.View.Span[0, 2]);
    }

    [Fact]
    public void ScaledDifferenceIgnoresAnOutlierWhenSettingItsGain() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass black = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.UnitW, 8)], extent);
        PixelPass source = PassEncoderTests.Data([.. Enumerable.Repeat(new Vector4(0.0625f, 0f, 0f, 1f), 7), Vector4.One], extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(0.25f, 1f, 8f, Quantile: 0.5f));
        PixelFrame result = PassEncoder.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(Vector4.One, result.View.Span[0, 7]);
    }

    [Fact]
    public void ReachRestrictsTheHotspotWithoutCroppingTheStatistics() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW,
            Vector4.UnitW, new(0.25f, 0.25f, 0.25f, 0.5f), Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass reference = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.UnitW, 8)], extent);
        Measurement.Reach meter = new(reference, Quantile: 1f, Interior: Some(new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing)));
        MeasuredValue.Reach reach = Assert.IsType<MeasuredValue.Reach>(PassEncoder.Measure(source, meter).Run());

        Assert.Equal(1f, reach.Quantile, 1e-5f);
        Assert.Equal(1.5f / 8f, reach.Mean, 1e-5f);
        Assert.Equal(0.5f, reach.Peak, 1e-5f);
        Assert.Equal(new Vector2(5.5f / 8f, 0.5f), reach.Place.Vector);
    }

    [Fact]
    public void IdenticalStraightColorsHaveNoPreferredHotspot() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([.. Enumerable.Repeat(new Vector4(0.25f), 8)], extent);
        PixelPass reference = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, 8)], extent);

        Assert.Equal(new MeasuredValue.Reach(UnitPoint.Center, 0f, 0f, 0f),
            Assert.IsType<MeasuredValue.Reach>(PassEncoder.Measure(source, new Measurement.Reach(reference)).Run()));
    }

    [Fact]
    public void NoOverlapIsNotAnExactMatch() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.One, Vector4.Zero], extent);
        PixelPass reference = PassEncoderTests.Data([Vector4.Zero, Vector4.One], extent);
        Expect.FailedReason(PassEncoder.Measure(source, new Measurement.Reach(reference)).RunSafe(), ImagingReason.NoSamples);
    }

    [Fact]
    public void EachChromaticBandNormalizesByItsOwnWeightAndArea() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([new(0.5f, 0f, 0f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), Vector4.One, Vector4.UnitW], extent);
        UnitRect left = new(UnitPoint.Start, UnitPoint.Bottom);
        Measurement.ChromaticProfile profile = new(Gamut.StandardRgb, [
            new ChromaticBand(left, new ChromaticWeight.Uniform()),
            new ChromaticBand(left, new ChromaticWeight.Powered(1f, 1f)),
            new ChromaticBand(new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing), new ChromaticWeight.LinearLuma(-0.5f, 1f)),
        ]);
        MeasuredValue.ChromaticProfile measured = Assert.IsType<MeasuredValue.ChromaticProfile>(PassEncoder.Measure(source, profile).Run());

        Assert.Equal(0.25f, measured.MeanChroma, 1e-5f);
        Assert.Collection(measured.Bands,
            static band => Assert.Equal(new Vector3(0.75f, 0.25f, 0.25f), band),
            static band => Assert.Equal(Vector3.UnitX, band),
            static band => Assert.Equal(Vector3.One, band));
    }

    [Fact]
    public void ToneExtremesStayInTheirOwnTilesAndIgnoreTransparentPixels() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Vector4.UnitW, Vector4.One,
            new(0.5f, 0.5f, 0.5f, 1f), new(2f, 2f, 2f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.75f, 0.75f, 0.75f, 1f)], extent);
        Measurement.Tones tones = new(PixelExtent.Validated(2, 2).ThrowIfFail(), Gamut.StandardRgb, 0f, 1f);
        MeasuredValue.Tones measured = Assert.IsType<MeasuredValue.Tones>(PassEncoder.Measure(source, tones).Run());

        Assert.Equal<(float, float)>([(0.25f, 0.25f), (0f, 1f), (0.5f, 1f), (0.25f, 0.75f)], measured.Grid.Cells.ToArray());
    }
}
