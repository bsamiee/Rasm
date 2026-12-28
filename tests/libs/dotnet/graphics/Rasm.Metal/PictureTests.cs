using System.Drawing;
using System.Numerics;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CsCheck;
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
using Rasm.Imaging.Shading;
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
    public void TheColorOnlyGraphKeepsTheOrderAndPartialStrengthOfNoncommutingGrades() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture input = TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f), new(0.125f, 0.375f, 2f, 1f)], extent);
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new PrimaryGrade(Black: 0.125f)) with { Mix = 0.5f },
            EffectSamples.Entry(new SceneExposure(1f)),
        ]).ThrowIfFail();
        EffectGraph graph = chain.Graph(new Picture.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = TestHost.Renderer.Rendered(graph.Colored(input), extent).Run();

        Expect.Close([new(0.375f, 0.875f, 1.875f, 1f), new(0.125f, 0.625f, 3.875f, 1f)], graded.View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void TheColorOnlyGraphKeepsTheExposureAKindAddsToItsPicture() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        EffectKind<SceneExposure> brighter = EffectKind.Of<SceneExposure>("brighter", EffectStage.SceneLight, EffectFamily.Grading) with { Exposure = 1f };
        Effect grade = EffectSamples.Entry(brighter, new SceneExposure(1f));
        EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail()
            .Graph(new Picture.Frame(), new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();

        PixelFrame graded = TestHost.Renderer.Rendered(graph.Colored(TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f)], extent)), extent).Run();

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
        PixelFrame output = TestHost.Renderer.Rendered(grade.Root, extent).Run();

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
            Picture matte = TextureSamples.Pass(PixelSamples.Create(grid.Width, grid.Height, p =>
                new Vector4(new Vector3((p.X + 0.5f) / (4f * grid.Width) + 0.75f * (p.Y + 0.5f) / grid.Height), 1f)), grid);
            Effect grade = EffectSamples.Entry(new SceneExposure(-2f)) with { Where = new CoverageSource.Subject() };
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
            Picture input = TextureSamples.Pass(PixelSamples.Create(width, height, static _ => Vector4.One), extent);
            EffectGraph graph = EffectChain.Validated([grade]).ThrowIfFail().Graph(input, context, EffectFiles.Create()).Run();
            Rectangle crop = new(3, 5, width - 5, height - 8);
            PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(graph.Root, new ImageFilter.Crop(crop)),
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
        Picture input = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => p.X is 16 ? Vector4.One : Vector4.UnitW), extent);
        Picture share = TextureSamples.Pass(PixelSamples.Create(32, 3, static p => new Vector4(new Vector3(p.Y / 2f), 1f)), extent);
        WarpMap.Homography shift = new(Matrix3x2.CreateTranslation(8f, 0f)) { Share = new VaryingNumber(0.5f, -1f, Some(share)) };
        Picture moved = input.Through(new Warp(shift) { Sampler = new(Sampling.Nearest, WrapMode.Clamp, WrapMode.Clamp) });
        PixelFrame image = TestHost.Renderer.Rendered(moved, extent).Run();

        Vector4[] expected = PixelSamples.Create(32, 3, static p => p.X == 20 - 4 * p.Y ? Vector4.One : Vector4.UnitW);
        Vector4[] actual = [.. image.View.Span];
        Assert.Equal(expected, actual);
    }

    [Fact]
    public void OppositeMattesPartitionTheLightAddedByAnExposure() {
        PixelExtent extent = PixelExtent.Validated(29, 7).ThrowIfFail();
        Picture input = TextureSamples.Pass(PixelSamples.Create(29, 7, static _ => new Vector4(0.75f, 0.25f, 1.5f, 1f)), extent);
        Picture subject = TextureSamples.Pass(PixelSamples.Create(29, 7, static p => new Vector4(new Vector3(p.X / 28f), 1f)), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(subject) };
        Vector4[] Exposed(bool inverted) {
            Coverage area = new(new CoverageLayer(new CoverageSource.Subject()) { Inverted = inverted });
            EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(1f)) with { Where = area }]).ThrowIfFail();
            PixelFrame result = TestHost.Renderer.Rendered(chain.Graph(input, context, EffectFiles.Create()).Run().Root, extent).Run();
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
        Picture input = TextureSamples.Pass(pixels, extent);
        Picture mask = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW, Vector4.One], extent);
        Picture graded = BlendingMode.Normal.Mixed(input, input.Exposed(2f), 1f,
            [new Mask(MaskOperation.Multiply, MaskKey.Lightness(Gamut.StandardRgb), Some(mask), Inverted: false)]).IfNone(input);

        Expect.Close([pixels[0], pixels[1], new Vector4(4f, 4f, 4f, 1f)], TestHost.Renderer.Rendered(graded, extent).Run().View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void SubtractingBeforeMultiplyingChangesWhichLightSurvives() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        Picture half = TextureSamples.Pass([new Vector4(0.5f, 0.5f, 0.5f, 1f)], extent);
        Picture quarter = TextureSamples.Pass([new Vector4(0.25f, 0.25f, 0.25f, 1f)], extent);
        MaskKey key = MaskKey.Lightness(Gamut.StandardRgb);
        Picture result = BlendingMode.Normal.Composite(quarter, TextureSamples.Pass([Vector4.One], extent), 1f, [
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
            new Mask(MaskOperation.Subtract, key, Some(quarter), Inverted: false),
            new Mask(MaskOperation.Multiply, key, Some(half), Inverted: false),
        ]);

        Assert.Equal(0.25f + 0.75f / 8f, TestHost.Renderer.Rendered(result, extent).Run().View.Span[0, 0].X, 1e-5f);
    }

    [Fact]
    public void AddingTwoMasksTakesTheUnionAfterInvertingTheSecond() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        Picture white = TextureSamples.Pass([Vector4.One, Vector4.One], extent);
        Vector4 dark = new(0.25f, 0.25f, 0.25f, 1f);
        Vector4 bright = new(0.75f, 0.75f, 0.75f, 1f);
        MaskKey key = MaskKey.Lightness(Gamut.StandardRgb);
        Picture result = BlendingMode.Normal.Composite(black, white, 1f, [
            new Mask(MaskOperation.Add, key, Some(TextureSamples.Pass([dark, bright], extent)), Inverted: false),
            new Mask(MaskOperation.Add, key, Some(TextureSamples.Pass([dark, bright], extent)), Inverted: true),
        ]);

        Expect.Close([bright, bright], TestHost.Renderer.Rendered(result, extent).Run().View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void IsolatingASubjectDimsOnlyTheOutsideAndOutlinesTheBoundaryOfASmallMatte() {
        PixelExtent extent = PixelExtent.Validated(32, 8).ThrowIfFail();
        Picture mask = TextureSamples.Pass(PixelSamples.Create(8, 2, static p => p.X < 4 ? Vector4.UnitW : Vector4.One),
            PixelExtent.Validated(8, 2).ThrowIfFail());
        Vector4 red = new(1f, 0f, 0f, 1f);
        Vector4 blue = new(0f, 0f, 1f, 1f);
        Vector4 dimmed = new(new Vector3(0.2126f * 0.25f), 1f);
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => red), extent);
        SignalLight ink = new(blue, ColorTransform.Of([]));
        PositionalOperation.Overlay isolate = new(mask, ink, Gamut.StandardRgb) { Of = imaging_measure.red, Origin = 0.5f, OriginWidth = 2f, KeptFrom = 0.5f, Saturation = 0f, Dim = 0.25f };
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Positional(source, isolate), extent).Run();

        Vector4[] expected = PixelSamples.Create(extent.Width, 1, p => p.X switch { < 15 => dimmed, < 17 => blue, _ => red });
        Expect.Close(expected, result.View.Span.GetRowSpan(4), 0.0002f);
    }

    // --- [DIFFERENCES]

    [Fact]
    public void DifferenceMeasuresStraightColorBeforeApplyingItsOwnOpacity() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture reference = TextureSamples.Pass(PixelSamples.Create(4, 1, static _ => new Vector4(0.25f, 0.25f, 0.25f, 0.5f)), extent);
        Picture source = TextureSamples.Pass([new(0.125f), new(0.15625f, 0.09375f, 0.125f, 0.25f), new(1f, 0f, 0.5f, 1f), new(0.125f, 0.125f, 0.125f, 0.25f)], extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(reference), DifferenceGain.Fixed(2f)) { Alpha = new DifferenceAlpha(0.25f, 0.75f, 1f) };
        PixelFrame output = TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.75f, 0.75f, 0.75f, 0.75f), output.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.375f, 0.125f, 0.25f, 0.5f), output.View.Span[0, 1]);
        Assert.Equal(new Vector4(0.75f, 0f, 0.375f, 0.75f), output.View.Span[0, 2]);
        Assert.Equal(new Vector4(0.125f, 0.125f, 0.125f, 0.25f), output.View.Span[0, 3]);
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
    [InlineData(0.0625f, 0.15625f, 1f, 8f, 0.625f)]
    [InlineData(0.0625f, 0.21875f, 1f, 8f, 0.75f)]
    [InlineData(0.03125f, 0.5f, 1f, 6f, 0.6875f)]
    [InlineData(0.125f, 0.0625f, 2f, 6f, 0.75f)]
    public void AutomaticDifferenceGainRoundsHalfwayToEvenAndStaysInsideItsLimits(float delta, float target, float low, float high, float red) {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        Picture source = TextureSamples.Pass([new(delta, 0f, 0f, 1f), new(0f, delta, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(black), new DifferenceGain(low, high) { Target = target });

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(red, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.5f, red, 0.5f, 1f), result.View.Span[0, 1]);
    }

    [Fact]
    public void AutomaticDifferenceGainDividesByItsFloorWhenTheMeasuredDifferenceIsSmaller() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture black = TextureSamples.Pass([Vector4.UnitW, Vector4.UnitW], extent);
        Picture source = TextureSamples.Pass([new(0.0625f, 0f, 0f, 1f), new(0f, 0.0625f, 0f, 1f)], extent);
        PositionalOperation.Difference view = new(new Measurement.Difference(black), new DifferenceGain(1f, 8f) { Target = 0.25f, Floor = 0.125f });

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Positional(source, view), extent).Run();

        Assert.Equal(new Vector4(0.625f, 0.5f, 0.5f, 1f), result.View.Span[0, 0]);
        Assert.Equal(new Vector4(0.5f, 0.625f, 0.5f, 1f), result.View.Span[0, 1]);
    }

    [Fact]
    public void ReachRestrictsTheHotspotWithoutCroppingTheStatistics() {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.One, Vector4.UnitW, Vector4.UnitW, Vector4.UnitW,
            Vector4.UnitW, new(0.25f, 0.25f, 0.25f, 0.5f), Vector4.UnitW, Vector4.UnitW], extent);
        Picture reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Measurement.Difference meter = new(reference) { Interior = new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing) };
        PictureDifference reach = TestHost.Renderer.Measured(source.Read(meter)).Run();

        Assert.Equal(1f, reach.Quantile, 1e-5f);
        Assert.Equal(1.5f / 8f, reach.Mean, 1e-5f);
        Assert.Equal(0.5f, reach.Peak, 1e-5f);
        Assert.Equal(new Vector2(5.5f / 8f, 0.5f), reach.Place.Vector);
    }

    [Fact]
    public void IdenticalStraightColorsHaveNoPreferredHotspot() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(4, 2, static _ => new Vector4(0.25f)), extent);
        Picture reference = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One), extent);

        Assert.Equal(new PictureDifference(UnitPoint.Center, 0f, 0f, 0f) { Psnr = double.PositiveInfinity, Nrmse = Some(0d) },
            TestHost.Renderer.Measured(source.Read(new Measurement.Difference(reference) { Quantile = Fraction.Create(0.95f) })).Run());
    }

    [Fact]
    public void NoOverlapIsNotAnExactMatch() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.One, Vector4.Zero], extent);
        Picture reference = TextureSamples.Pass([Vector4.Zero, Vector4.One], extent);
        Expect.FailedReason(TestHost.Renderer.Measured(source.Read(new Measurement.Difference(reference))).RunSafe(), ImagingReason.NoSamples);
    }

    // --- [MEASUREMENTS]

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

    [Fact]
    public void EachChromaticBandNormalizesByItsOwnWeightAndArea() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(0.5f, 0f, 0f, 0.5f), new(0.5f, 0.5f, 0.5f, 1f), Vector4.One, Vector4.UnitW], extent);
        UnitRect left = new(UnitPoint.Start, UnitPoint.Bottom);
        Seq<Measurement.Statistics> bands = [
            new() { Region = left },
            new() { Region = left, LightPower = 1f, ChromaPower = 1f },
            new() { Region = new UnitRect(UnitPoint.Top, UnitPoint.BottomTrailing), LightPower = 1f, Offset = -0.5f },
        ];
        (PixelStatistics chroma, Seq<PixelStatistics> measured) = TestHost.Renderer.Measured((
                source.Read(new Measurement.Statistics(imaging_measure.spread)), bands.Traverse(band => source.Read(band)).As())
            .Apply(static (chroma, measured) => (chroma, measured)).As()).Run();

        Assert.Equal(0.25f, chroma.Mean.X, 1e-5f);
        Assert.Collection(measured.Map(static band => band.Mean.AsVector3()),
            static band => Assert.Equal(new Vector3(0.75f, 0.25f, 0.25f), band),
            static band => Expect.Close(Vector3.UnitX, band, 1e-5d),
            static band => Assert.Equal(Vector3.One, band));
    }

    [Fact]
    public void ToneExtremesStayInTheirOwnTilesAndIgnoreTransparentPixels() {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.Zero, new(0.125f, 0.125f, 0.125f, 0.5f), Vector4.UnitW, Vector4.One,
            new(0.5f, 0.5f, 0.5f, 1f), new(2f, 2f, 2f, 1f), new(0.25f, 0.25f, 0.25f, 1f), new(0.75f, 0.75f, 0.75f, 1f)], extent);
        Measurement.Tones tones = new(PixelExtent.Validated(2, 2).ThrowIfFail(), Fraction.MinValue, Fraction.MaxValue);
        ReadOnlyMemory2D<Option<LevelRange>> measured = TestHost.Renderer.Measured(source.Read(tones)).Run();

        Assert.Equal([(0.25f, 0.25f), (0f, 1f), (0.5f, 1f), (0.25f, 0.75f)], toSeq(measured.Span.ToArray().Cast<Option<LevelRange>>()).Somes().Map(static cell => (cell.Low, cell.High)),
            static (a, b) => float.Abs(a.Item1 - b.Item1) < 1e-5f && float.Abs(a.Item2 - b.Item2) < 1e-5f);
    }

    [Fact]
    public void AHotPixelAndADeadPixelDoNotChooseTheSurfaceForAnOtherwiseGrayTile() {
        PixelExtent extent = PixelExtent.Validated(20, 20).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(20, 20, static p => p.Index switch {
            0 => Vector4.One,
            399 => Vector4.UnitW,
            _ => new Vector4(new Vector3(0.18f), 1f),
        }), extent);
        Measurement.Tones tones = new(PixelExtent.Validated(1, 1).ThrowIfFail(), Fraction.Create(0.05f), Fraction.Create(0.95f));
        ReadOnlyMemory2D<Option<LevelRange>> read = TestHost.Renderer.Measured(source.Read(tones)).Run();

        (float dark, float light) = Assert.Single(toSeq(read.Span.ToArray().Cast<Option<LevelRange>>()).Somes().Map(static cell => (cell.Low, cell.High)));
        Assert.InRange(dark, 0.17f, 0.19f);
        Assert.Equal(dark, light);
    }
}
