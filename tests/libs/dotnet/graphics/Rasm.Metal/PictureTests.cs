using System.Drawing;
using System.Numerics;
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
using Rasm.Skia.Editing.Values;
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
        PixelFrame frame = MetalRenderer.Rendered(new PixelPass.Quantized(TextureSamples.Pass(source, extent), screen), extent).Run();

        Vector4[] pixels = [.. frame.View.Span];
        Assert.All(pixels.Chunk(64), static (tile, lit) => {
            Assert.All(tile, static pixel => Assert.True(pixel == Vector4.One || pixel == Vector4.UnitW));
            Assert.Equal(lit, tile.Count(static pixel => pixel == Vector4.One));
        });
    }

    [Fact]
    public void TheColorOnlyGraphKeepsTheOrderAndPartialStrengthOfNoncommutingGrades() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass input = TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f), new(0.125f, 0.375f, 2f, 1f)], extent);
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new Levels(Black: 0.125f)) with { Mix = 0.5f },
            EffectSamples.Entry(new SceneExposure(1f)),
        ]).ThrowIfFail();
        EffectGraph graph = chain.Graph(new PixelPass.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = MetalRenderer.Rendered(graph.Colored(input), extent).Run();

        Expect.Close([new(0.375f, 0.875f, 1.875f, 1f), new(0.125f, 0.625f, 3.875f, 1f)], graded.View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void TheColorOnlyGraphKeepsTheExposureAKindAddsToItsPicture() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        EffectKind<SceneExposure> brighter = EffectKind.Of<SceneExposure>(Guid.NewGuid(), EffectStage.SceneLight, EffectFamily.Grading) with { Exposure = 1f };
        Effect grade = EffectSamples.Entry(brighter, new SceneExposure(1f));
        EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail()
            .Graph(new PixelPass.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = MetalRenderer.Rendered(graph.Colored(TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f)], extent)), extent).Run();

        Expect.Close([new(1f, 2f, 4f, 1f)], graded.View.Span.GetRowSpan(0), 1e-5f);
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
            Subject = Some(TextureSamples.Pass([Vector4.One, Vector4.UnitW], extent)),
        };
        EffectGraph grade = opened.Graph(TextureSamples.Pass([gray, gray], extent), context, EffectFiles.Create()).Run();
        PixelFrame output = MetalRenderer.Rendered(grade.Root, extent).Run();

        float screened = float.Sqrt(1.5f * 1.5f + 1.25f * 1.25f - 1f) - 1f;
        Expect.Close([new(new Vector3((0.5f + screened) / 4f), 1f), new(new Vector3(0.25f), 1f)], output.View.Span.GetRowSpan(0), 1e-6f);
    }

    // --- [MASKS]

    [Fact]
    public void AQuarterResolutionMatteFollowsTheFrameThroughAnOffCentreCrop()
        => Gen.Int[2, 6].Select(Gen.Int[2, 4]).Sample(static sample => {
            int width = sample.Item1 * 8;
            int height = sample.Item2 * 8;
            PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
            PixelExtent grid = PixelExtent.Validated(width / 4, height / 4).ThrowIfFail();
            PixelPass matte = TextureSamples.Pass(PixelSamples.Create(grid.Width, grid.Height, p =>
                new Vector4(new Vector3((p.X + 0.5f) / (4f * grid.Width) + 0.75f * (p.Y + 0.5f) / grid.Height), 1f)), grid);
            Effect grade = EffectSamples.Entry(new SceneExposure(-2f)) with { Where = new CoverageSource.Subject() };
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
            PixelPass input = TextureSamples.Pass(PixelSamples.Create(width, height, static _ => Vector4.One), extent);
            EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail().Graph(input, context, EffectFiles.Create()).Run();
            Rectangle crop = new(3, 5, width - 5, height - 8);
            PixelFrame result = MetalRenderer.Rendered(new PixelPass.Filtered(graph.Root, new ImageFilter.Crop(crop)),
                PixelExtent.Validated(crop.Width, crop.Height).ThrowIfFail()).Run();

            Vector4[] expected = PixelSamples.Create(crop.Width, crop.Height, p => {
                float share = (crop.Left + p.X + 0.5f) / (4f * width) + 0.75f * (crop.Top + p.Y + 0.5f) / height;
                return new Vector4(new Vector3(1f - 0.75f * share), 1f);
            });
            Expect.Close(expected, [.. result.View.Span], 0.001f);
        }, iter: 12, threads: 1);

    [Fact]
    public void ALocallyReversedWarpMovesOneImpulseInEachDirectionWithoutGhosts() {
        PixelExtent extent = PixelExtent.Validated(32, 3).ThrowIfFail();
        PixelPass input = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => p.X is 16 ? Vector4.One : Vector4.UnitW), extent);
        PixelPass share = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => new Vector4(new Vector3(p.Y / 2f), 1f)), extent);
        CoordinateMap.Planar shift = new(Matrix3x2.CreateTranslation(8f, 0f), new(Sampling.Nearest, WrapMode.Clamp, WrapMode.Clamp));
        PixelPass.Warped moved = new(input, [new WarpSample(shift, Vector4.One)]) { Share = new VaryingNumber(0.5f, -1f, Some(share)) };
        PixelFrame image = MetalRenderer.Rendered(moved, extent).Run();

        Vector4[] expected = PixelSamples.Create(32, 3, static p => p.X == 20 - 4 * p.Y ? Vector4.One : Vector4.UnitW);
        Vector4[] actual = [.. image.View.Span];
        Assert.Equal(expected, actual);
    }

    [Fact]
    public void OppositeMattesPartitionTheLightAddedByAnExposure() {
        PixelExtent extent = PixelExtent.Validated(29, 7).ThrowIfFail();
        PixelPass input = TextureSamples.Pass(PixelSamples.Create(29, 7, static _ => new Vector4(0.75f, 0.25f, 1.5f, 1f)), extent);
        PixelPass subject = TextureSamples.Pass(PixelSamples.Create(29, 7, static p => new Vector4(new Vector3(p.X / 28f), 1f)), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(subject) };
        Vector4[] Exposed(bool inverted) {
            Coverage area = new(new CoverageLayer(new CoverageSource.Subject()) { Inverted = inverted });
            EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(1f)) with { Where = area }]).ThrowIfFail();
            PixelFrame result = MetalRenderer.Rendered(chain.Graph(input, context, EffectFiles.Create()).Run().Root, extent).Run();
            return [.. result.View.Span];
        }

        Vector4[] direct = Exposed(inverted: false);
        Vector4[] inverse = Exposed(inverted: true);

        Assert.Equal(new Vector4(1.5f, 0.5f, 3f, 1f), inverse[0]);
        Assert.Equal(new Vector4(1.5f, 0.5f, 3f, 1f), direct[28]);
        Assert.All(direct.Zip(inverse), static pair =>
            Expect.Close(new Vector4(2.25f, 0.75f, 4.5f, 2f), pair.First + pair.Second, 1e-5d));
    }

    [Fact]
    public void ZeroCoveragePreservesEmissionAndTranslucencyBesideAFullyExposedPixel() {
        PixelExtent extent = PixelExtent.Validated(3, 1).ThrowIfFail();
        Vector4[] pixels = [new(3f, 2f, 1f, 0f), new(0.5f, 0.25f, 0.125f, 0.25f), Vector4.One];
        PixelPass input = TextureSamples.Pass(pixels, extent);
        PixelPass mask = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW, Vector4.One], extent);
        PixelPass graded = BlendingMode.Normal.Mixed(input, input.Exposed(2f), 1f,
            [new Mask(MaskOperation.Multiply, new MaskKey.Lightness(Gamut.StandardRgb), Some(mask), Inverted: false)]).IfNone(input);

        Expect.Close([pixels[0], pixels[1], new Vector4(4f, 4f, 4f, 1f)], MetalRenderer.Rendered(graded, extent).Run().View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void SubtractingBeforeMultiplyingChangesWhichLightSurvives() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelPass half = TextureSamples.Pass([new Vector4(0.5f, 0.5f, 0.5f, 1f)], extent);
        PixelPass quarter = TextureSamples.Pass([new Vector4(0.25f, 0.25f, 0.25f, 1f)], extent);
        MaskKey.Lightness key = new(Gamut.StandardRgb);
        PixelPass result = BlendingMode.Normal.Composite(quarter, TextureSamples.Pass([Vector4.One], extent), 1f, [
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
            new Mask(MaskOperation.Subtract, key, Some(quarter), Inverted: false),
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
        ]);

        Assert.Equal(0.25f + 0.75f / 8f, MetalRenderer.Rendered(result, extent).Run().View.Span[0, 0].X, 1e-5f);
    }

    [Fact]
    public void AddingTwoMasksTakesTheUnionAfterInvertingTheSecond() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass white = TextureSamples.Pass([Vector4.One, Vector4.One], extent);
        Vector4 dark = new(0.25f, 0.25f, 0.25f, 1f);
        Vector4 bright = new(0.75f, 0.75f, 0.75f, 1f);
        MaskKey.Lightness key = new(Gamut.StandardRgb);
        PixelPass result = BlendingMode.Normal.Composite(black, white, 1f, [
            new Mask(MaskOperation.Add, key, Some(TextureSamples.Pass([dark, bright], extent)), Inverted: false),
            new Mask(MaskOperation.Add, key, Some(TextureSamples.Pass([dark, bright], extent)), Inverted: true),
        ]);

        Expect.Close([bright, bright], MetalRenderer.Rendered(result, extent).Run().View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void IsolatingASubjectDimsOnlyTheOutsideAndOutlinesTheBoundaryOfASmallMatte() {
        PixelExtent extent = PixelExtent.Validated(32, 8).ThrowIfFail();
        PixelPass mask = TextureSamples.Pass(PixelSamples.Create(8, 2, static p => p.X < 4 ? Vector4.UnitW : Vector4.One),
            PixelExtent.Validated(8, 2).ThrowIfFail());
        Vector4 red = new(1f, 0f, 0f, 1f);
        Vector4 blue = new(0f, 0f, 1f, 1f);
        Vector4 dimmed = new(new Vector3(0.2126f * 0.25f), 1f);
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => red), extent);
        SignalLight ink = new(blue, ColorTransform.Of([]));
        PositionalOperation.Isolation isolate = new(mask, Gamut.StandardRgb, ink, Saturation: 0f, Dim: 0.25f, LineWidth: 2f, OutlineOpacity: 1f);
        PixelFrame result = MetalRenderer.Rendered(new PixelPass.Positional(source, isolate), extent).Run();

        Vector4[] expected = PixelSamples.Create(extent.Width, 1, p => p.X switch { < 15 => dimmed, < 17 => blue, _ => red });
        Expect.Close(expected, result.View.Span.GetRowSpan(4), 0.0002f);
    }

    // --- [DIFFERENCES]

    [Fact]
    public void DifferenceMeasuresStraightColorBeforeApplyingItsOwnOpacity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass reference = TextureSamples.Pass(PixelSamples.Create(4, 1, static _ => new Vector4(0.25f, 0.25f, 0.25f, 0.5f)), extent);
        PixelPass source = TextureSamples.Pass([new(0.125f), new(0.15625f, 0.09375f, 0.125f, 0.25f), new(1f, 0f, 0.5f, 1f), new(0.125f, 0.125f, 0.125f, 0.25f)], extent);
        PositionalOperation.Difference view = new(reference, new DifferenceGain.Fixed(2f), Alpha: Some(new DifferenceAlpha(0.25f, 0.75f, 1f)));
        PixelFrame output = MetalRenderer.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.75f, 0.75f, 0.75f), output.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.375f, 0.125f, 0.25f, 0.5f), output.View.Span[0, 1]);
        Assert.Equal(new Vector4(0.75f, 0f, 0.375f, 0.75f), output.View.Span[0, 2]);
        Assert.Equal(new Vector4(0.125f, 0.125f, 0.125f, 0.25f), output.View.Span[0, 3]);
    }

    [Fact]
    public void ScaledDifferenceIgnoresAnOutlierWhenSettingItsGain() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(8, 1, static p => p.X is 7 ? Vector4.One : new Vector4(0.0625f, 0f, 0f, 1f)), extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(0.25f, 1f, 8f, Quantile: 0.5f));
        PixelFrame result = MetalRenderer.Rendered(new PixelPass.Positional(source, view), extent).Run();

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
        PixelPass black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass source = TextureSamples.Pass([new(delta, 0f, 0f, 1f), new(0f, delta, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(target, low, high, Quantile: 1f));

        PixelFrame result = MetalRenderer.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(red, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.5f, red, 0.5f, 1f), result.View.Span[0, 1]);
    }

    [Fact]
    public void AutomaticDifferenceGainDividesByItsFloorWhenTheMeasuredDifferenceIsSmaller() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass source = TextureSamples.Pass([new(0.0625f, 0f, 0f, 1f), new(0f, 0.0625f, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(black, new DifferenceGain.Scaled(0.25f, 1f, 8f, Quantile: 1f, Floor: 0.125f));

        PixelFrame result = MetalRenderer.Rendered(new PixelPass.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.625f, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.5f, 0.625f, 0.5f, 1f), result.View.Span[0, 1]);
    }

    [Fact]
    public void ReachRestrictsTheHotspotWithoutCroppingTheStatistics() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW,
            Vector4.UnitW, new(0.25f, 0.25f, 0.25f, 0.5f), Vector4.UnitW, Vector4.UnitW], extent);
        PixelPass reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Measurement.Reach meter = new(reference, Quantile: 1f, Interior: Some(new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing)));
        MeasuredValue.Reach reach = Assert.IsType<MeasuredValue.Reach>(MetalRenderer.Measure(source, meter).Run());

        Assert.Equal(1f, reach.Quantile, 1e-5f);
        Assert.Equal(1.5f / 8f, reach.Mean, 1e-5f);
        Assert.Equal(0.5f, reach.Peak, 1e-5f);
        Assert.Equal(new Vector2(5.5f / 8f, 0.5f), reach.Place.Vector);
    }

    [Fact]
    public void IdenticalStraightColorsHaveNoPreferredHotspot() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(4, 2, static _ => new Vector4(0.25f)), extent);
        PixelPass reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        Assert.Equal(new MeasuredValue.Reach(UnitPoint.Center, 0f, 0f, 0f),
            Assert.IsType<MeasuredValue.Reach>(MetalRenderer.Measure(source, new Measurement.Reach(reference, Quantile: 0.95f)).Run()));
    }

    [Fact]
    public void NoOverlapIsNotAnExactMatch() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([Vector4.One, Vector4.Zero], extent);
        PixelPass reference = TextureSamples.Pass([Vector4.Zero, Vector4.One], extent);
        Expect.FailedReason(MetalRenderer.Measure(source, new Measurement.Reach(reference, Quantile: 0.95f)).RunSafe(), ImagingReason.NoSamples);
    }

    // --- [MEASUREMENTS]

    [Fact]
    public void ContourLinesTakeOppositeInksAroundAWiderZeroLineOnMiddleGrayAndHatchOnlyAboveTheBurnStop() {
        PixelExtent extent = PixelExtent.Validated(25, 5).ThrowIfFail();
        PixelPass light = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p =>
            new Vector4(new Vector3(0.18f * float.Exp2((p.X - 12) / 4f)), 1f)), extent);
        PixelPass black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Vector4 red = new(1f, 0f, 0f, 1f);
        Vector4 blue = new(0f, 0f, 1f, 1f);
        SignalLight warm = new(red, ColorTransform.Of([]));
        SignalLight cold = new(blue, ColorTransform.Of([]));
        PositionalOperation.Contours lines = new(light, Gamut.StandardRgb, warm, cold, warm, Step: 2f, Saturation: 1f, Dim: 1f,
            LineWidth: 1f, ZeroWidth: 2f, LineOpacity: 1f, HatchPitch: 6f, BurnOpacity: 0.5f, BurnStops: Some(2.6f));
        PixelFrame image = MetalRenderer.Rendered(new PixelPass.Positional(black, lines), extent).Run();

        Vector4[] expected = PixelSamples.Create(extent.Width, 1, p => p.X switch {
            4 or 12 => blue,
            11 or 13 => new Vector4(0f, 0f, 0.5f, 1f),
            20 => red,
            23 => new Vector4(0.5f, 0f, 0f, 1f),
            _ => Vector4.UnitW,
        });
        Expect.Close(expected, image.View.Span.GetRowSpan(2), 1e-5f);
    }

    [Fact]
    public void EachChromaticBandNormalizesByItsOwnWeightAndArea() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([new(0.5f, 0f, 0f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), Vector4.One, Vector4.UnitW], extent);
        UnitRect left = new(UnitPoint.Start, UnitPoint.Bottom);
        Measurement.ChromaticProfile profile = new(Gamut.StandardRgb, [
            new ChromaticBand(left, new ChromaticWeight.Uniform()),
            new ChromaticBand(left, new ChromaticWeight.Powered(1f, 1f)),
            new ChromaticBand(new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing), new ChromaticWeight.LinearLuma(-0.5f, 1f)),
        ]);
        MeasuredValue.ChromaticProfile measured = Assert.IsType<MeasuredValue.ChromaticProfile>(MetalRenderer.Measure(source, profile).Run());

        Assert.Equal(0.25f, measured.MeanChroma, 1e-5f);
        Assert.Collection(measured.Bands,
            static band => Assert.Equal(new Vector3(0.75f, 0.25f, 0.25f), band),
            static band => Expect.Close(Vector3.UnitX, band, 1e-5d),
            static band => Assert.Equal(Vector3.One, band));
    }

    [Fact]
    public void ToneExtremesStayInTheirOwnTilesAndIgnoreTransparentPixels() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelPass source = TextureSamples.Pass([Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Vector4.UnitW, Vector4.One,
            new(0.5f, 0.5f, 0.5f, 1f), new(2f, 2f, 2f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.75f, 0.75f, 0.75f, 1f)], extent);
        Measurement.Tones tones = new(PixelExtent.Validated(2, 2).ThrowIfFail(), Gamut.StandardRgb, 0f, 1f);
        MeasuredValue.Tones measured = Assert.IsType<MeasuredValue.Tones>(MetalRenderer.Measure(source, tones).Run());

        Assert.Equal([(0.25f, 0.25f), (0f, 1f), (0.5f, 1f), (0.25f, 0.75f)], measured.Grid.Cells.ToArray(),
            static (a, b) => float.Abs(a.Item1 - b.Item1) < 1e-5f && float.Abs(a.Item2 - b.Item2) < 1e-5f);
    }

    [Fact]
    public void AHotPixelAndADeadPixelDoNotChooseTheSurfaceForAnOtherwiseGrayTile() {
        PixelExtent extent = PixelExtent.Validated(20, 20).ThrowIfFail();
        PixelPass source = TextureSamples.Pass(PixelSamples.Create(20, 20, static p => p.Index switch {
            0 => Vector4.One,
            399 => Vector4.UnitW,
            _ => new Vector4(new Vector3(0.18f), 1f),
        }), extent);
        Measurement.Tones tones = new(PixelExtent.Validated(1, 1).ThrowIfFail(), Gamut.StandardRgb, 0.05f, 0.95f);
        MeasuredValue.Tones read = Assert.IsType<MeasuredValue.Tones>(MetalRenderer.Measure(source, tones).Run());

        (float dark, float light) = Assert.Single(read.Grid.Cells.ToArray());
        Assert.InRange(dark, 0.17f, 0.19f);
        Assert.Equal(dark, light);
    }
}
