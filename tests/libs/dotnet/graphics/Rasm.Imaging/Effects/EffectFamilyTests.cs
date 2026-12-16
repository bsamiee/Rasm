using System.Collections.Generic;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EffectFamilyTests(Fixtures fixtures) {

    // --- [FORMATION]

    private static readonly Seq<(ToneMapping View, Type Operation)> s_views = [
        (new ToneMapping.AgXView(), typeof(ColorTransform.Cube)),
        (new ToneMapping.AgXFalseColor(), typeof(ColorTransform.ChannelCurve)),
        (new ToneMapping.AcesOutput(), typeof(ColorTransform.Aces)),
        (ToneMapping.FilmicView.Default, typeof(ColorTransform.ChannelCurve)),
        (ToneMapping.FilmPrint.Default, typeof(ColorTransform.Film)),
        (new ToneMapping.TonyMcMapface(), typeof(ColorTransform.Cube)),
        (ToneMapping.Sigmoid.Default, typeof(ToneCurveShape.Sigmoid)),
        (ToneMapping.HablePiecewise.Default, typeof(ToneCurveShape.Segmented)),
        (ToneMapping.Logarithmic.Default, typeof(ToneCurveShape.Drago)),
        (new ToneMapping.Photoreceptor(), typeof(ColorTransform.Photoreceptor)),
        (new ToneMapping.Reinhard(), typeof(ToneCurveShape.Reinhard)),
        (new ToneMapping.ReinhardExtended(), typeof(ToneCurveShape.ReinhardExtended)),
        (ToneMapping.Hable.Default, typeof(ToneCurveShape.Hable)),
        (new ToneMapping.PbrNeutral(), typeof(ColorTransform.PbrNeutral)),
    ];

    private static readonly Seq<DisplayDevice> s_displays = [DisplayDevice.Srgb, DisplayDevice.DisplayP3, DisplayDevice.Rec2020, DisplayDevice.Rec2100PqHdr];

    public static IEnumerable<TheoryDataRow<Type, int>> FormationCases
        => s_views.Map(static view => new TheoryDataRow<Type, int>(view.View.GetType(), 0))
            .Concat(s_displays.Tail.Map(static (_, at) => new TheoryDataRow<Type, int>(typeof(ToneMapping.AgXView), at + 1)));

    [Theory]
    [MemberData(nameof(FormationCases))]
    public void EveryFormationViewRoutesItsSpecifiedOperationAndDeclaresTheChosenDisplay(Type kind, int display) {
        (ToneMapping view, Type operation) = Assert.Single(s_views.Filter(row => row.View.GetType() == kind));
        DisplayDevice device = s_displays[display];
        ImageFormation state = new(view, device);
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context();

        PixelPass.Point planned = Assert.IsType<PixelPass.Point>(PassOf(state, input, context));
        EffectContext formed = state.After(1f, context);

        Assert.Same(input, planned.Input);
        Assert.Contains(operation, planned.Transform.Steps.Map(static step => step is ColorTransform.ToneCurve tone ? tone.Shape.GetType() : step.GetType()));
        Assert.True(formed.Formed);
        Assert.Equal(device, formed.Display);
        Assert.Equal(device.Encoding.Gamut, formed.Working);
        Assert.Equal(device.Encoding.Transfer, formed.Signal);
        Assert.Equal(context.Extent, formed.Extent);
        Assert.Equal(context.Exposure, formed.Exposure);
    }

    // --- [VIDEO]

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public void NonpositiveScanlineCountsAreRefused(int count) {
        Assert.False(ScanLines.TryCreate(count, out _, out Fault<ImagingReason>? fault));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(fault).Reason);
    }

    [Fact]
    public void CrtWithNoActiveComponentIsAnIdentityButScanlinesCarryTheirFramePhase() {
        CrtDisplay neutral = CrtDisplay.Default with { MaskStrength = 0f, ScanlineDepth = 0f, Collapse = 0f, Curvature = 0f, Glow = None };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context() with { Time = Some(NodaTime.Duration.FromSeconds(2)) };
        CrtDisplay lines = neutral with { Lines = ScanLines.Create(1), Interlaced = true, ScanlineDepth = 0.625f, Pitch = ShortSideLength.Create(0.125f) };

        Assert.True(neutral.Pass(input, context).ThrowIfFail().IsNone);
        PixelPass.Positional active = Assert.IsType<PixelPass.Positional>(PassOf(lines, input, context));
        PositionalOperation.Raster raster = Assert.IsType<PositionalOperation.Raster>(active.Operation);
        Assert.Same(input, active.Input);
        Assert.Equal(1, raster.Lines);
        Assert.True(raster.Interlaced);
        Assert.Equal(59L, raster.Count);
        Assert.Equal(22.5d, raster.Pitch);
        Assert.Equal(0.625d, raster.Depth);
        Assert.Equal(Vector2.One, raster.Beam);
    }

    [Theory]
    [InlineData(0f, 0f)]
    [InlineData(0.4f, 0f)]
    [InlineData(0f, 0.8f)]
    public void AnalogVideoWithEitherSnowFactorAbsentAndNoOtherNoiseIsAnIdentity(float snow, float density)
        => Assert.True((AnalogVideo.Default with { Snow = AnalogSnow.Default with { Amount = snow, Density = density } })
            .Pass(new PixelPass.Frame(), EffectChainTests.Context()).ThrowIfFail().IsNone);

    [Fact]
    public void AnalogHumUsesFractionalPhaseAndRec709Luminance() {
        AnalogVideo state = AnalogVideo.Default with { Matrix = VideoStandard.Rec709, Snow = AnalogSnow.Default with { Hum = 0.6f, HumRate = 0.5f }, Seed = 93 };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Positional output = Assert.IsType<PixelPass.Positional>(PassOf(state, input, EffectChainTests.Context() with { Time = Some(NodaTime.Duration.FromSeconds(2.5d)) }));
        PositionalOperation.Snow snow = Assert.IsType<PositionalOperation.Snow>(output.Operation);

        Assert.Same(input, output.Input);
        Assert.Equal(0.25d, snow.HumPhase, 8);
        Assert.Equal(0.6f, snow.Hum);
        Assert.Equal(new Vector3(0.2126f, 0.7152f, 0.0722f), snow.Luma);
        Assert.Equal(93, snow.Seed.Seed);
    }

    [Theory]
    [InlineData(1, 2, 2)]
    [InlineData(100, 6, 8)]
    public void CodecPreservesAspectWithNearestEvenTieRoundingAndRoutesQuality(int quality, int codedLines, int codedWidth) {
        CodecDamage state = CodecDamage.Default with { Quality = quality, Coded = Some(ScanLines.Create(codedLines)), Generations = 3, ColorType = JpegColor.Ratio444 };
        EffectContext context = EffectChainTests.Context() with { Extent = PixelExtent.Validated(5, 4).ThrowIfFail() };
        PixelPass input = new PixelPass.Frame();

        PixelPass.Quantized output = Assert.IsType<PixelPass.Quantized>(PassOf(state, input, context));
        QuantizationScheme.Jpeg jpeg = Assert.IsType<QuantizationScheme.Jpeg>(output.Scheme);
        PixelExtent coded = jpeg.Coded.IfNone(static () => throw new InvalidOperationException("Requested codec scale missing"));

        Assert.Same(input, output.Input);
        Assert.Equal(codedWidth, coded.Width);
        Assert.Equal(codedLines, coded.Height);
        Assert.Equal(quality, jpeg.Codec.Quality);
        Assert.Equal(JpegColor.Ratio444, jpeg.Codec.Color);
        Assert.Equal(3, jpeg.Generations);
        Assert.Equal<Transfer>(Transfer.Gamma.Srgb, jpeg.Encoding);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public void InvalidCodecQualityIsRejected(int quality)
        => _ = Expect.FailedReason((CodecDamage.Default with { Quality = quality }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    // --- [OPTICS]

    [Fact]
    public void DisabledFlareDoesNotDemandSceneLightsButActiveSunFlareDoes() {
        LensFlare dark = LensFlare.Default with { Source = new FlareSource.Sun(), Hotspot = None, Starburst = None, Bar = None, Ring = None, Ghosts = None };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context();

        Assert.True(dark.Pass(input, context).ThrowIfFail().IsNone);
        _ = Expect.FailedReason((dark with { Hotspot = Some(-2f) }).Pass(input, context), ImagingReason.Missing);
    }

    [Fact]
    public void ScreenFlareUsesImageCoordinatesAndNeverDemandsOcclusionGeometry() {
        FlareSource source = new FlareSource.Point(new Vector2(0.25f, 0.75f)) { Occlusion = true };

        (LightAnchor anchor, Option<PixelPass> depth) = source.Located(EffectChainTests.Context()).ThrowIfFail().IfNone(static () => throw new InvalidOperationException("Screen anchor missing"));

        Assert.Empty(source.Needs.Guides);
        Assert.Equal(new Vector2(80f, 135f), Assert.IsType<LightAnchor.Screen>(anchor).Position);
        Assert.True(depth.IsNone);
    }

    // --- [DETAIL]

    [Fact]
    public void EdgeLinesWithoutWidthAreAnIdentityButMagnitudeDoesNotDependOnWidth() {
        EdgeDetect lines = EdgeDetect.Default with { Rendering = new EdgeRendering.Lines { Width = None } };
        PixelPass input = new PixelPass.Frame();

        Assert.True(lines.Pass(input, EffectChainTests.Context()).ThrowIfFail().IsNone);
        EdgeDetect magnitude = lines with { Rendering = new EdgeRendering.Magnitude() };
        PixelPass.Positional output = Assert.IsType<PixelPass.Positional>(PassOf(magnitude, input, EffectChainTests.Context()));
        Assert.IsType<PositionalOperation.Premultiply>(output.Operation);
    }

    // --- [PRINT]

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void PosterizeRejectsFewerThanTwoLevels(int levels)
        => _ = Expect.FailedReason((Posterize.Default with { Levels = levels }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    [Fact]
    public void PosterizeUsesMaximumCodeOneBelowTheLevelsAndPixelScaledDitherCell() {
        Posterize state = new(5, 0.375f, 0.625f) { DitherCell = Some(ShortSideLength.Create(0.125f)) };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Quantized output = Assert.IsType<PixelPass.Quantized>(PassOf(state, input, EffectChainTests.Context()));
        QuantizationScheme.Posterized quantized = Assert.IsType<QuantizationScheme.Posterized>(output.Scheme);

        Assert.Same(input, output.Input);
        Assert.Equal(4f, quantized.Levels.MaxCode);
        Assert.Equal(0.375f, quantized.PreserveHue);
        Assert.Equal(0.625f, quantized.Amount);
        Assert.Equal(22.5f, quantized.Cell);
    }

    [Theory]
    [InlineData("")]
    [InlineData("aa")]
    [InlineData("A\n")]
    [InlineData("A\u2028")]
    public void GlyphCellsRejectEmptyRepeatedAndNonprintingGraphemes(string characters)
        => _ = Expect.FailedReason((GlyphCells.Default with { Characters = characters }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    [Fact]
    public void GlyphCellsPreserveUnicodeGraphemesFontAndPixelPitchInTheirAtlas() {
        GlyphCells state = GlyphCells.Default with { Characters = " A\u0301😀", Font = GlyphFont.Courier, Size = ShortSideLength.Create(0.125f), Seed = 83 };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Generated output = Assert.IsType<PixelPass.Generated>(PassOf(state, input, EffectChainTests.Context()));
        ProceduralField.GlyphTiles glyphs = Assert.IsType<ProceduralField.GlyphTiles>(output.Field);

        Assert.Same(input, glyphs.Input);
        Assert.Equal([" ", "A\u0301", "😀"], glyphs.Atlas.Elements, StringComparer.Ordinal);
        Assert.Equal("Courier", glyphs.Atlas.Font);
        Assert.Equal(22.5d, glyphs.Atlas.Cell);
        Assert.Equal(23, glyphs.Atlas.Side);
        Assert.Equal(2, glyphs.Atlas.Columns);
        Assert.Equal(83, glyphs.Seed.Seed);
    }

    // --- [WARPING]

    [Fact]
    public async Task AZeroDisplacementDoesNotReadItsImageButAnActiveDisplacementReportsTheMissingFile() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string file = Path.Combine(folder.FullName, "missing.png");
        MapDisplacement.Displaced still = new(MapReading.Gradient) { Source = Some(file) };
        PixelPass input = new PixelPass.Frame();

        EffectGraph inactive = await EffectChainTests.Chain(EffectChainTests.Entry<MapDisplacement>(still)).Graph(input, EffectChainTests.Context(), EffectFiles.Create()).RunAsync(TestContext.Current.CancellationToken);
        Assert.Empty(inactive.Steps);
        Assert.Same(input, inactive.Root);
        Assert.True(inactive.Context.Images.IsEmpty);

        IO<EffectGraph> active = EffectChainTests.Chain(EffectChainTests.Entry<MapDisplacement>(still with { Amount = new Vector2(0.1f, -0.2f) }))
            .Graph(input, EffectChainTests.Context(), EffectFiles.Create());
        Assert.Equal<object>(file, (await Expect.FailReasonAsync(active, ImagingReason.Unreadable)).Subject);
    }

    [Theory]
    [InlineData(0, 1f)]
    [InlineData(-1, 1f)]
    [InlineData(3, 0f)]
    [InlineData(3, float.PositiveInfinity)]
    [InlineData(3, float.NaN)]
    public void KaleidoscopeRejectsInvalidMirrorCountsAndZoom(int mirrors, float zoom)
        => _ = Expect.FailedReason((Kaleidoscope.Default with { Mirrors = mirrors, Zoom = zoom }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    [Fact]
    public void KaleidoscopeConvertsRotationToRadiansAndPreservesOffCenterMirrorPlacement() {
        Kaleidoscope state = Kaleidoscope.Default with { Mirrors = 1, Rotation = Angle.FromDegrees(270), Center = new Vector2(0.2f, 0.7f), Zoom = 2.5f };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Warped output = Assert.IsType<PixelPass.Warped>(PassOf(state, input, EffectChainTests.Context()));
        CoordinateMap.Displacement map = Assert.IsType<CoordinateMap.Displacement>(Assert.Single(output.Samples).Map);
        Displacement.Kaleidoscope mirrors = Assert.IsType<Displacement.Kaleidoscope>(map.Field);

        Assert.Same(input, output.Input);
        Assert.Equal(new Vector2(0.2f, 0.7f), map.Center);
        Assert.Equal(1, mirrors.Count);
        Assert.Equal(float.Pi * 1.5f, mirrors.Rotation, 5);
        Assert.Equal(2.5f, mirrors.Zoom);
    }

    [Fact]
    public void CornerPinRefusesSelfIntersectingCornersAndUnchangedRectangleHasNoPass() {
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context();

        Assert.True(CornerPin.Default.Pass(input, context).ThrowIfFail().IsNone);
        _ = Expect.FailedReason((CornerPin.Default with { TopRight = Corner(1f, 1f), BottomRight = Corner(1f, 0f) }).Pass(input, context), ImagingReason.Degenerate);
    }

    [Fact]
    public void CornerPinInverseHomographyMapsAQuadBackToTheFullSourceRectangle() {
        CornerPin state = CornerPin.Default with { TopLeft = Corner(0.2f, 0.1f), TopRight = Corner(0.85f, 0.15f), BottomRight = Corner(0.95f, 0.9f), BottomLeft = Corner(0.12f, 0.82f) };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Warped output = Assert.IsType<PixelPass.Warped>(PassOf(state, input, EffectChainTests.Context()));
        CoordinateMap.Planar map = Assert.IsType<CoordinateMap.Planar>(Assert.Single(output.Samples).Map);

        Assert.Same(input, output.Input);
        Assert.All(Seq((new Vector2(64f, 18f), Vector2.Zero), (new Vector2(272f, 27f), new Vector2(320f, 0f)),
            (new Vector2(304f, 162f), new Vector2(320f, 180f)), (new Vector2(38.4f, 147.6f), new Vector2(0f, 180f))), pair => {
                Vector4 homogeneous = Vector4.Transform(new Vector4(pair.Item1, 0f, 1f), map.Homography);
                Vector2 source = new Vector2(homogeneous.X, homogeneous.Y) / homogeneous.W;
                Assert.InRange(Vector2.Distance(source, pair.Item2), 0f, 0.002f);
            });
    }

    private static UnitPoint Corner(float x, float y) => new(Fraction.Clamped(x), Fraction.Clamped(y));

    // --- [PATTERNS]

    [Fact]
    public void BlackbodyRampHasPhysicalWarmToCoolChromaticityAndMidpointTemperature() {
        RampTable glow = new Blackbody(UnitsNet.Temperature.FromKelvins(1800d), UnitsNet.Temperature.FromKelvins(6200d)).Glow(Gamut.StandardRgb);
        int midpoint = glow.Samples.Length / 2;
        Unicolour middle = new Wacton.Unicolour.Temperature(1800d + 4400d * midpoint / (glow.Samples.Length - 1)).Emission(Gamut.StandardRgb);

        Assert.Equal(RampSampling.Endpoint, glow.Sampling);
        Vector4 center = glow.Samples[midpoint];
        Assert.Equal((float)middle.RgbLinear.R, center.X);
        Assert.Equal((float)middle.RgbLinear.G, center.Y);
        Assert.Equal((float)middle.RgbLinear.B, center.Z);
        Assert.All(glow.Samples, static sample => {
            Assert.True(float.IsFinite(sample.X) && float.IsFinite(sample.Y) && float.IsFinite(sample.Z));
            Assert.Equal(1f, sample.W);
        });
        Assert.True(glow.Samples[0].X > 2f * glow.Samples[0].Y);
        Assert.True(glow.Samples[^1].Z / glow.Samples[^1].X > glow.Samples[0].Z / glow.Samples[0].X);
    }

    // --- [ARRANGEMENT]

    private static PixelPass PassOf<T>(T state, PixelPass input, EffectContext context) where T : class, IEffect<T>
        => state.Pass(input, context).ThrowIfFail().Map(PixelPass (result) => result switch {
            EffectResult.Picture { Pass: var pass } => pass,
            EffectResult.Layer { Pass: var pass } => pass,
            EffectResult.Light { Pass: var pass } => pass,
            EffectResult.Movement { Samples: var samples } => new PixelPass.Warped(input, samples),
        }).IfNone(static () => throw new InvalidOperationException($"Expected a pass from {typeof(T).Name}"));
}
