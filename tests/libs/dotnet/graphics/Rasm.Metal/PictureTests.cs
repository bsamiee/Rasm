using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using CsCheck;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class PictureTests {
    [Fact]
    public void ACompleteOrderedDitherTileConservesMeanLightAtEveryRepresentableCoverage() {
        PixelExtent extent = PixelExtent.Validated(8, 8 * 65).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(new Vector3(p.Y / 8 / 64f), 1f));
        QuantizationScheme.Uniform screen = new(Quantizer.Validated(2).ThrowIfFail(), Dither.Bayer8, 1f);
        PixelFrame frame = PassEncoder.Rendered(new PixelPass.Quantized(PassEncoderTests.Data(source, extent), screen), extent).Run();

        Assert.All(MemoryMarshal.Cast<float, Vector4>(frame.Block).ToArray().Chunk(64), static (tile, lit) => {
            Assert.All(tile, static pixel => Assert.True(pixel == Vector4.One || pixel == Vector4.UnitW));
            Assert.Equal(lit, tile.Count(static pixel => pixel == Vector4.One));
        });
    }

    [Fact]
    public void TheColorOnlyGraphKeepsTheOrderAndPartialStrengthOfNoncommutingGrades() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass input = PassEncoderTests.Data([new(0.25f, 0.5f, 1f, 1f), new(0.125f, 0.375f, 2f, 1f)], extent);
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new Levels(Black: 0.125f)) with { Mix = 0.5f },
            EffectSamples.Entry(new SceneExposure(1f)),
        ]).ThrowIfFail();
        EffectGraph graph = chain.Graph(new PixelPass.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = PassEncoder.Rendered(graph.Colored(input), extent).Run();

        Expect.Close([new(0.375f, 0.875f, 1.875f, 1f), new(0.125f, 0.625f, 3.875f, 1f)], MemoryMarshal.Cast<float, Vector4>(graded.Block), 1e-5f);
    }

    [Fact]
    public void AReopenedReplacementKeepsTheLocalSelectionAndScreensBeforeTheFollowingExposure() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Effect held = EffectSamples.Entry(new SceneExposure(2f)) with { Mix = 0.5f, Where = new CoverageSource.Subject() };
        Effect replacement = EffectSamples.Entry(new SceneExposure(-1f)) with { Blend = BlendingMode.Screen, Where = Coverage.Highlights };
        Effect finish = EffectSamples.Entry(new SceneExposure(-1f));
        EffectChain edited = EffectChain.Validated([held, finish]).ThrowIfFail()
            .Applied(new EffectEdit.Replace(replacement.Replacing(held))).ThrowIfFail();
        JsonElement saved = JsonSerializer.SerializeToElement(edited, EffectCatalog.Standard.Info);
        EffectChain opened = Assert.IsType<EffectChain>(saved.Deserialize(EffectCatalog.Standard.Info));
        Vector4 gray = new(new Vector3(0.5f), 1f);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) {
            Subject = Some(PassEncoderTests.Data([Vector4.One, Vector4.UnitW], extent)),
        };
        EffectGraph grade = opened.Graph(PassEncoderTests.Data([gray, gray], extent), context, EffectFiles.Create()).Run();
        PixelFrame output = PassEncoder.Rendered(grade.Root, extent).Run();

        Assert.Equal(new Vector4(new Vector3(9f / 32f), 1f), output.View.Span[0, 0]);
        Assert.Equal(new Vector4(new Vector3(0.25f), 1f), output.View.Span[0, 1]);
    }

    [Fact]
    public void AQuarterResolutionMatteFollowsTheFrameThroughAnOffCentreCrop()
        => Gen.Int[2, 6].Select(Gen.Int[2, 4]).Sample(static sample => {
            int width = sample.Item1 * 8;
            int height = sample.Item2 * 8;
            PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
            PixelExtent grid = PixelExtent.Validated(width / 4, height / 4).ThrowIfFail();
            PixelPass matte = PassEncoderTests.Data(PixelSamples.Create(grid.Width, grid.Height, p =>
                new Vector4(new Vector3((p.X + 0.5f) / (4f * grid.Width) + 0.75f * (p.Y + 0.5f) / grid.Height), 1f)), grid);
            Effect grade = EffectSamples.Entry(new SceneExposure(-2f)) with { Where = new CoverageSource.Subject() };
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
            PixelPass input = PassEncoderTests.Data(PixelSamples.Create(width, height, static _ => Vector4.One), extent);
            EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail().Graph(input, context, EffectFiles.Create()).Run();
            Rectangle crop = new(3, 5, width - 5, height - 8);
            PixelFrame result = PassEncoder.Rendered(new PixelPass.Filtered(graph.Root, new ImageFilter.Crop(crop)),
                PixelExtent.Validated(crop.Width, crop.Height).ThrowIfFail()).Run();

            Vector4[] expected = PixelSamples.Create(crop.Width, crop.Height, p => {
                float share = (crop.Left + p.X + 0.5f) / (4f * width) + 0.75f * (crop.Top + p.Y + 0.5f) / height;
                return new Vector4(new Vector3(1f - 0.75f * share), 1f);
            });
            Expect.Close(expected, MemoryMarshal.Cast<float, Vector4>(result.Block), 0.001f);
        }, iter: 12, threads: 1);

    [Fact]
    public void ALocallyReversedWarpMovesOneImpulseInEachDirectionWithoutGhosts() {
        PixelExtent extent = PixelExtent.Validated(32, 3).ThrowIfFail();
        PixelPass input = PassEncoderTests.Data(PixelSamples.Create(32, 3, static p => p.X is 16 ? Vector4.One : Vector4.UnitW), extent);
        PixelPass share = PassEncoderTests.Data(PixelSamples.Create(32, 3, static p => new Vector4(new Vector3(p.Y / 2f), 1f)), extent);
        CoordinateMap.Planar shift = new(Matrix3x2.CreateTranslation(8f, 0f), Sampling.Nearest, (WrapMode.Clamp, WrapMode.Clamp));
        PixelPass.Warped moved = new(input, [new WarpSample(shift, Vector4.One)]) { Share = new VaryingNumber(0.5f, -1f, Some(share)) };
        PixelFrame image = PassEncoder.Rendered(moved, extent).Run();

        Vector4[] expected = PixelSamples.Create(32, 3, static p => p.X == 20 - 4 * p.Y ? Vector4.One : Vector4.UnitW);
        Assert.Equal(expected, MemoryMarshal.Cast<float, Vector4>(image.Block).ToArray());
    }

    [Fact]
    public void OppositeMattesPartitionTheLightAddedByAnExposure() {
        PixelExtent extent = PixelExtent.Validated(29, 7).ThrowIfFail();
        PixelPass input = PassEncoderTests.Data(PixelSamples.Create(29, 7, static _ => new Vector4(0.75f, 0.25f, 1.5f, 1f)), extent);
        PixelPass subject = PassEncoderTests.Data(PixelSamples.Create(29, 7, static p => new Vector4(new Vector3(p.X / 28f), 1f)), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(subject) };
        Vector4[] Exposed(bool inverted) {
            Coverage area = new(new CoverageLayer(new CoverageSource.Subject()) { Inverted = inverted });
            EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(1f)) with { Where = area }]).ThrowIfFail();
            PixelFrame result = PassEncoder.Rendered(chain.Graph(input, context, EffectFiles.Create()).Run().Root, extent).Run();
            return MemoryMarshal.Cast<float, Vector4>(result.Block).ToArray();
        }

        Vector4[] direct = Exposed(inverted: false);
        Vector4[] inverse = Exposed(inverted: true);

        Assert.Equal(new Vector4(1.5f, 0.5f, 3f, 1f), inverse[0]);
        Assert.Equal(new Vector4(1.5f, 0.5f, 3f, 1f), direct[28]);
        Assert.All(direct.Zip(inverse), static pair =>
            Expect.Close(new Vector4(2.25f, 0.75f, 4.5f, 2f), pair.First + pair.Second, 1e-5d, static (a, b) => Vector4.Distance(a, b)));
    }

    [Fact]
    public void ZeroCoveragePreservesEmissionAndTranslucencyBesideAFullyExposedPixel() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Vector4[] pixels = [new(3f, 2f, 1f, 0f), new(0.5f, 0.25f, 0.125f, 0.25f), Vector4.One];
        PixelPass input = PassEncoderTests.Data(pixels, extent);
        PixelPass mask = PassEncoderTests.Data([Vector4.UnitW, Vector4.UnitW, Vector4.One], extent);
        PixelPass graded = BlendingMode.Normal.Mixed(input, input.Exposed(2f), 1f,
            [new Mask(MaskOperation.Multiply, new MaskKey.Lightness(Gamut.StandardRgb), Some(mask), Inverted: false)]).IfNone(input);

        Expect.Close([pixels[0], pixels[1], new Vector4(4f, 4f, 4f, 1f)], MemoryMarshal.Cast<float, Vector4>(PassEncoder.Rendered(graded, extent).Run().Block), 1e-5f);
    }

    [Fact]
    public void SubtractingBeforeMultiplyingChangesWhichLightSurvives() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelPass half = PassEncoderTests.Data([new Vector4(0.5f, 0.5f, 0.5f, 1f)], extent);
        PixelPass quarter = PassEncoderTests.Data([new Vector4(0.25f, 0.25f, 0.25f, 1f)], extent);
        MaskKey.Lightness key = new(Gamut.StandardRgb);
        PixelPass result = BlendingMode.Normal.Composite(quarter, PassEncoderTests.Data([Vector4.One], extent), 1f, [
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
            new Mask(MaskOperation.Subtract, key, Some(quarter), Inverted: false),
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
        ]);

        Assert.Equal(0.25f + 0.75f / 8f, PassEncoder.Rendered(result, extent).Run().View.Span[0, 0].X, 1e-5f);
    }

    [Fact]
    public void AddingTwoMasksTakesTheUnionAfterInvertingTheSecond() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass black = PassEncoderTests.Data([Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass white = PassEncoderTests.Data([Vector4.One, Vector4.One], extent);
        Vector4 dark = new(0.25f, 0.25f, 0.25f, 1f);
        Vector4 bright = new(0.75f, 0.75f, 0.75f, 1f);
        MaskKey.Lightness key = new(Gamut.StandardRgb);
        PixelPass result = BlendingMode.Normal.Composite(black, white, 1f, [
            new Mask(MaskOperation.Add, key, Some(PassEncoderTests.Data([dark, bright], extent)), Inverted: false),
            new Mask(MaskOperation.Add, key, Some(PassEncoderTests.Data([dark, bright], extent)), Inverted: true),
        ]);

        Expect.Close([bright, bright], MemoryMarshal.Cast<float, Vector4>(PassEncoder.Rendered(result, extent).Run().Block), 1e-5f);
    }

    [Fact]
    public void IsolatingASubjectDimsOnlyTheOutsideAndOutlinesTheBoundaryOfASmallMatte() {
        PixelExtent extent = PixelExtent.Validated(32, 8).ThrowIfFail();
        PixelPass mask = PassEncoderTests.Data(PixelSamples.Create(8, 2, static p => p.X < 4 ? Vector4.UnitW : Vector4.One),
            PixelExtent.Validated(8, 2).ThrowIfFail());
        Vector4 red = new(1f, 0f, 0f, 1f);
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, _ => red), extent);
        SignalLight ink = new(new Vector4(0f, 0f, 1f, 1f), ColorTransform.Of([]));
        PositionalOperation.Isolation isolate = new(mask, Gamut.StandardRgb, ink, Saturation: 0f, Dim: 0.5f, LineWidth: 2f, OutlineOpacity: 1f);
        PixelFrame result = PassEncoder.Rendered(new PixelPass.Positional(source, isolate), extent).Run();

        Expect.Close(new Vector4(new Vector3(0.1063f), 1f), result.View.Span[4, 3], 0.0002d, static (a, b) => Vector4.Distance(a, b));
        Assert.True(result.View.Span[4, 15].Z > 0.5f);
        Assert.Equal(red, result.View.Span[4, 28]);
    }

    [Fact]
    public void EquallySpacedStopsPutTheZeroLineOnMiddleGrayWithOppositeInksAboveAndBelow() {
        PixelExtent extent = PixelExtent.Validated(25, 5).ThrowIfFail();
        PixelPass light = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static p =>
            new Vector4(new Vector3(0.18f * float.Exp2((p.X - 12) / 4f)), 1f)), extent);
        PixelPass black = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        SignalLight warm = new(new Vector4(1f, 0f, 0f, 1f), ColorTransform.Of([]));
        SignalLight cold = new(new Vector4(0f, 0f, 1f, 1f), ColorTransform.Of([]));
        PositionalOperation.Contours lines = new(light, Gamut.StandardRgb, warm, cold, warm, Step: 2f, Saturation: 1f, Dim: 1f,
            LineWidth: 1f, ZeroWidth: 2f, LineOpacity: 1f, HatchPitch: 6f, BurnOpacity: 0.5f, BurnStops: Some(6f));
        PixelFrame image = PassEncoder.Rendered(new PixelPass.Positional(black, lines), extent).Run();

        Assert.True(image.View.Span[2, 4].Z > 0.5f);
        Assert.Equal(Vector4.UnitW, image.View.Span[2, 8]);
        Assert.True(image.View.Span[2, 12].Z > 0.5f);
        Assert.Equal(Vector4.UnitW, image.View.Span[2, 16]);
        Assert.True(image.View.Span[2, 20].X > 0.5f);
    }

    [Fact]
    public void DifferenceMeasuresStraightColorBeforeApplyingItsOwnOpacity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass reference = PassEncoderTests.Data(PixelSamples.Create(4, 1, static _ => new Vector4(0.25f, 0.25f, 0.25f, 0.5f)), extent);
        PixelPass source = PassEncoderTests.Data([new(0.125f), new(0.15625f, 0.09375f, 0.125f, 0.25f), new(1f, 0f, 0.5f, 1f), new(0.125f, 0.125f, 0.125f, 0.25f)], extent);
        PositionalOperation.Difference view = new(reference, new DifferenceGain.Fixed(2f), Alpha: Some(new DifferenceAlpha(0.25f, 0.75f, 1f)));
        PixelFrame output = PassEncoder.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.75f, 0.75f, 0.75f), output.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.375f, 0.125f, 0.25f, 0.5f), output.View.Span[0, 1]);
        Assert.Equal(new Vector4(0.75f, 0f, 0.375f, 0.75f), output.View.Span[0, 2]);
        Assert.Equal(new Vector4(0.125f, 0.125f, 0.125f, 0.25f), output.View.Span[0, 3]);
    }

    [Fact]
    public void ScaledDifferenceIgnoresAnOutlierWhenSettingItsGain() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass black = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(8, 1, static p => p.X is 7 ? Vector4.One : new Vector4(0.0625f, 0f, 0f, 1f)), extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(0.25f, 1f, 8f, Quantile: 0.5f));
        PixelFrame result = PassEncoder.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(Vector4.One, result.View.Span[0, 7]);
    }

    [Theory]
    [InlineData(0.0625f, 0.15625f, 1f, 8f, 0.625f)]
    [InlineData(0.0625f, 0.21875f, 1f, 8f, 0.75f)]
    [InlineData(0.03125f, 0.5f, 1f, 6f, 0.6875f)]
    [InlineData(0.125f, 0.0625f, 2f, 6f, 0.75f)]
    public void AutomaticDifferenceGainRoundsHalfwayToEvenAndStaysInsideItsLimits(float delta, float target, float low, float high, float red) {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass black = PassEncoderTests.Data([Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass source = PassEncoderTests.Data([new(delta, 0f, 0f, 1f), new(0f, delta, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(target, low, high, Quantile: 1f));

        PixelFrame result = PassEncoder.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(red, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.5f, red, 0.5f, 1f), result.View.Span[0, 1]);
    }

    [Fact]
    public void ReachRestrictsTheHotspotWithoutCroppingTheStatistics() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW,
            Vector4.UnitW, new(0.25f, 0.25f, 0.25f, 0.5f), Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass reference = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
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
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(4, 2, static _ => new Vector4(0.25f)), extent);
        PixelPass reference = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        Assert.Equal(new MeasuredValue.Reach(UnitPoint.Center, 0f, 0f, 0f),
            Assert.IsType<MeasuredValue.Reach>(PassEncoder.Measure(source, new Measurement.Reach(reference, Quantile: 0.95f)).Run()));
    }

    [Fact]
    public void NoOverlapIsNotAnExactMatch() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.One, Vector4.Zero], extent);
        PixelPass reference = PassEncoderTests.Data([Vector4.Zero, Vector4.One], extent);
        Expect.FailedReason(PassEncoder.Measure(source, new Measurement.Reach(reference, Quantile: 0.95f)).RunSafe(), ImagingReason.NoSamples);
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
            static band => Expect.Close(Vector3.UnitX, band, 1e-5d, static (a, b) => Vector3.Distance(a, b)),
            static band => Assert.Equal(Vector3.One, band));
    }

    [Fact]
    public void ToneExtremesStayInTheirOwnTilesAndIgnoreTransparentPixels() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data([Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Vector4.UnitW, Vector4.One,
            new(0.5f, 0.5f, 0.5f, 1f), new(2f, 2f, 2f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.75f, 0.75f, 0.75f, 1f)], extent);
        Measurement.Tones tones = new(PixelExtent.Validated(2, 2).ThrowIfFail(), Gamut.StandardRgb, 0f, 1f);
        MeasuredValue.Tones measured = Assert.IsType<MeasuredValue.Tones>(PassEncoder.Measure(source, tones).Run());

        Assert.Equal<(float, float)>([(0.25f, 0.25f), (0f, 1f), (0.5f, 1f), (0.25f, 0.75f)], measured.Grid.Cells.ToArray(),
            static (a, b) => float.Abs(a.Item1 - b.Item1) < 1e-5f && float.Abs(a.Item2 - b.Item2) < 1e-5f);
    }

    [Fact]
    public void AHotPixelAndADeadPixelDoNotChooseTheSurfaceForAnOtherwiseGrayTile() {
        PixelExtent extent = PixelExtent.Validated(20, 20).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(20, 20, static p => p.Index switch {
            0 => Vector4.One,
            399 => Vector4.UnitW,
            _ => new Vector4(new Vector3(0.18f), 1f),
        }), extent);
        Measurement.Tones tones = new(PixelExtent.Validated(1, 1).ThrowIfFail(), Gamut.StandardRgb, 0.05f, 0.95f);
        MeasuredValue.Tones read = Assert.IsType<MeasuredValue.Tones>(PassEncoder.Measure(source, tones).Run());

        (float dark, float light) = Assert.Single(read.Grid.Cells.ToArray());
        Assert.InRange(dark, 0.17f, 0.19f);
        Assert.Equal(dark, light);
    }
}
