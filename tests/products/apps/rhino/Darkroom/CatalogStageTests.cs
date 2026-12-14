using System.Collections.Generic;
using System.Numerics;
using CsCheck;
using Darkroom.Catalog;
using Darkroom.Chain;
using MathNet.Numerics.Integration;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatalogStageTests {

    // --- [CLOCKS]

    [Theory]
    [InlineData(999_999L)]
    [InlineData(8_000_000_001L)]
    [InlineData(0L)]
    [InlineData(-1L)]
    public void HoldOutsideOneMillisecondThroughEightSecondsIsRejected(long nanoseconds) {
        Assert.False(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(nanoseconds), out _, out Fault<DarkroomReason>? error));
        Assert.Equal(Some(DarkroomReason.HoldRange), Assert.IsType<Fault<DarkroomReason>>(error).Reason);
    }

    [Theory]
    [InlineData(1_000_000L)]
    [InlineData(8_000_000_000L)]
    public void InclusiveHoldLimitsAreAccepted(long nanoseconds)
        => Assert.Equal(NodaTime.Duration.FromNanoseconds(nanoseconds), Hold.Create(NodaTime.Duration.FromNanoseconds(nanoseconds)).Held(NodaTime.Duration.FromNanoseconds(nanoseconds)));

    [Theory]
    [InlineData(-201L, 4294967293u, -300L)]
    [InlineData(-200L, 4294967294u, -200L)]
    [InlineData(-1L, 4294967295u, -100L)]
    [InlineData(0L, 0u, 0L)]
    [InlineData(99L, 0u, 0L)]
    [InlineData(100L, 1u, 100L)]
    [InlineData(201L, 2u, 200L)]
    public void HoldUsesFloorRatherThanTruncationBeforeTheClockOrigin(long milliseconds, uint shot, long floor) {
        Hold hold = Hold.Create(NodaTime.Duration.FromMilliseconds(100));
        NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(milliseconds);

        Assert.Equal(shot, hold.Period(time));
        Assert.Equal(NodaTime.Duration.FromMilliseconds(floor), hold.Held(time));
    }

    [Fact]
    public void HeldTimeAlwaysBracketsTheInputWithinOnePeriod()
        => Gen.Int[1, 8_000].Select(Gen.Int[-20_000, 20_000]).Sample(static sample => {
            NodaTime.Duration interval = NodaTime.Duration.FromMilliseconds(sample.Item1);
            NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(sample.Item2);
            Hold hold = Hold.Create(interval);
            NodaTime.Duration held = hold.Held(time);

            Assert.True(held <= time && time < held + interval);
            Assert.Equal(held, hold.Held(held));
            Assert.Equal(held + interval, hold.Held(time + interval));
        });

    [Theory]
    [InlineData(5d, 2f, 3d, 11d)]
    [InlineData(16383d, 2f, 2d, 3d)]
    [InlineData(16384d, 0f, 600d, 0d)]
    [InlineData(-16385d, 1f, 0d, -1d)]
    [InlineData(7d, -2f, 5d, -3d)]
    public void TimingScalesSceneTimeBeforeWrappingAt16384Seconds(double clock, float pace, double scene, double expected)
        => Assert.Equal(NodaTime.Duration.FromSeconds(expected), new Timing(NodaTime.Duration.FromSeconds(clock), pace).At(Context() with { Time = Some(NodaTime.Duration.FromSeconds(scene)) }));

    [Fact]
    public void MissingSceneTimeUsesOnlyTheClockOffset()
        => Assert.Equal(NodaTime.Duration.FromSeconds(7.5d), new Timing(NodaTime.Duration.FromSeconds(7.5d), 23f).At(Context()));

    // --- [RAMPS]

    [Theory]
    [InlineData(false, 0.3d, 0.5d, 0.65d)]
    [InlineData(true, 0.2625d, 0.4625d, 0.70625d)]
    public void RampInterpolatesInLinearLightUsingTheUpperStopsEase(bool eased, double red, double green, double blue) {
        Seq<RampStop> ramp = [
            new(new Unicolour(ColourSpace.RgbLinear, 0.2d, 0.4d, 0.8d), 0.25f),
            new(new Unicolour(ColourSpace.RgbLinear, 0.6d, 0.8d, 0.2d), 0.75f) { Eased = eased },
        ];

        Vector4 light = Light(ramp, 0.375f);

        Assert.Equal(red, light.X, 6);
        Assert.Equal(green, light.Y, 6);
        Assert.Equal(blue, light.Z, 6);
    }

    [Theory]
    [InlineData(-0.1f, 0.2d)]
    [InlineData(0.25f, 0.2d)]
    [InlineData(0.75f, 0.6d)]
    [InlineData(1.4f, 0.6d)]
    public void RampSamplesClampOutsideTheFirstAndLastStop(float position, double expected) {
        Seq<RampStop> ramp = [
            new(new Unicolour(ColourSpace.RgbLinear, 0.2d, 0.4d, 0.8d), 0.25f),
            new(new Unicolour(ColourSpace.RgbLinear, 0.6d, 0.8d, 0.2d), 0.75f),
        ];

        Assert.Equal(expected, Light(ramp, position).X, 6);
    }

    private static Vector4 Light(Seq<RampStop> ramp, float position)
        => RampStop.Across(ramp, Gamut.StandardRgb).IfNone(static () => throw new InvalidOperationException("A nonempty ramp must have a color"))(position);

    [Fact]
    public void EmptyRampHasNoColorAndCannotBuildATable() {
        Assert.True(RampStop.Across([], Gamut.StandardRgb).IsNone);
        ImagingFault(RampTables.Of([], Gamut.StandardRgb), ImagingReason.NoSamples);
    }

    [Fact]
    public void BlackbodyRampHasPhysicalWarmToCoolChromaticityAndMidpointTemperature() {
        ColorRamp glow = new Blackbody(1800d, 6200d).Glow(Gamut.StandardRgb);
        int midpoint = glow.Samples.Length / 2;
        Unicolour middle = new Wacton.Unicolour.Temperature(1800d + (4400d * midpoint / (glow.Samples.Length - 1))).Emission(Gamut.StandardRgb);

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

    // --- [FORMATION]

    private static readonly Seq<(ToneMapping View, Type Operation)> s_views = [
        (ToneMapping.AgXView.Default, typeof(ColorTransform.Cube)),
        (ToneMapping.AgXFalseColor.Default, typeof(ColorTransform.ChannelCurve)),
        (new ToneMapping.AcesOutput(), typeof(ColorTransform.Aces)),
        (ToneMapping.FilmicView.Default, typeof(ColorTransform.ChannelCurve)),
        (ToneMapping.FilmPrint.Default, typeof(ColorTransform.Film)),
        (new ToneMapping.TonyMcMapface(), typeof(ColorTransform.Cube)),
        (ToneMapping.Sigmoid.Default, typeof(ToneCurveShape.Sigmoid)),
        (ToneMapping.HablePiecewise.Default, typeof(ToneCurveShape.Segmented)),
        (ToneMapping.Logarithmic.Default, typeof(ToneCurveShape.Drago)),
        (ToneMapping.Photoreceptor.Default, typeof(ColorTransform.Photoreceptor)),
        (new ToneMapping.Reinhard(), typeof(ToneCurveShape.Reinhard)),
        (ToneMapping.ReinhardExtended.Default, typeof(ToneCurveShape.ReinhardExtended)),
        (ToneMapping.Hable.Default, typeof(ToneCurveShape.Hable)),
        (new ToneMapping.PbrNeutral(), typeof(ColorTransform.PbrNeutral)),
    ];

    public static IEnumerable<TheoryDataRow<Type, string>> FormationCases
        => s_views.Map(static view => new TheoryDataRow<Type, string>(view.View.GetType(), Display.Srgb.Key))
            .Concat(Seq(Display.DisplayP3, Display.Rec2020, Display.Rec2100PqHdr)
                .Map(static display => new TheoryDataRow<Type, string>(typeof(ToneMapping.AgXView), display.Key)));

    [Theory]
    [MemberData(nameof(FormationCases))]
    public void EveryFormationViewRoutesItsSpecifiedOperationAndDeclaresTheChosenDisplay(Type kind, string key) {
        (ToneMapping view, Type operation) = Assert.Single(s_views.Filter(row => row.View.GetType() == kind));
        Display display = Assert.Single(Display.Items, item => string.Equals(item.Key, key, StringComparison.Ordinal));
        ImageFormation state = new(view, display);
        PixelPass input = new PixelPass.Frame();
        PassContext context = Context();

        PixelPass.Point planned = Assert.IsType<PixelPass.Point>(PassOf(state, input, context));
        PassContext formed = ImageFormation.Continued(state, 1f, context);

        Assert.Same(input, planned.Input);
        Assert.Contains(operation, planned.Transform.Steps.Map(static step => step is ColorTransform.ToneCurve tone ? tone.Shape.GetType() : step.GetType()));
        Assert.True(formed.Formed);
        Assert.Equal(display.Device, formed.Display);
        Assert.Equal(display.Device.Encoding.Gamut, formed.Working);
        Assert.Equal(display.Device.Encoding.Transfer, formed.Signal);
        Assert.Equal(context.Extent, formed.Extent);
        Assert.Equal(context.Exposure, formed.Exposure);
    }

    // --- [VIDEO]

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public void NonpositiveScanlineCountsAreRefused(int count) {
        Assert.False(ScanLines.TryCreate(count, out _, out Fault<DarkroomReason>? fault));
        Assert.Equal(Some(DarkroomReason.LineCount), Assert.IsType<Fault<DarkroomReason>>(fault).Reason);
    }

    [Fact]
    public void CrtWithNoActiveComponentIsAnIdentityButScanlinesCarryTheirFramePhase() {
        CrtDisplay neutral = CrtDisplay.Default with { MaskStrength = 0f, ScanlineDepth = 0f, Collapse = 0f, Curvature = 0f, Glow = None };
        PixelPass input = new PixelPass.Frame();
        PassContext context = Context() with { Time = Some(NodaTime.Duration.FromSeconds(2)) };
        CrtDisplay lines = neutral with { Lines = ScanLines.Create(1), Interlaced = true, ScanlineDepth = 0.625f, Pitch = ShortSideLength.Create(0.125f) };

        Assert.True(CrtDisplay.Pass(neutral, input, context).ThrowIfFail().IsNone);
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
        => Assert.True(AnalogVideo.Pass(AnalogVideo.Default with { Snow = snow, SnowDensity = density }, new PixelPass.Frame(), Context()).ThrowIfFail().IsNone);

    [Fact]
    public void AnalogHumUsesFractionalPhaseAndRec709Luminance() {
        AnalogVideo state = AnalogVideo.Default with { Matrix = VideoStandard.Rec709, Hum = 0.6f, HumRate = 0.5f, Seed = 93 };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Positional output = Assert.IsType<PixelPass.Positional>(PassOf(state, input, Context() with { Time = Some(NodaTime.Duration.FromSeconds(2.5d)) }));
        PositionalOperation.Snow snow = Assert.IsType<PositionalOperation.Snow>(output.Operation);

        Assert.Same(input, output.Input);
        Assert.Equal(0.25d, snow.HumPhase, 8);
        Assert.Equal(0.6f, snow.Hum);
        Assert.Equal(new Vector3(0.2126f, 0.7152f, 0.0722f), snow.Luma);
        Assert.Equal(93, snow.Seed.Seed);
    }

    // --- [OPTICS]

    [Fact]
    public void DisabledFlareDoesNotDemandSceneLightsButActiveSunFlareDoes() {
        LensFlare dark = LensFlare.Default with {
            Source = FlareSource.Default with { Anchor = FlareAnchor.Sun },
            Hotspot = None,
            Starburst = None,
            Bar = None,
            Ring = None,
            Ghosts = None,
        };
        PixelPass input = new PixelPass.Frame();
        PassContext context = Context();

        Assert.True(LensFlare.Pass(dark, input, context).ThrowIfFail().IsNone);
        Fin<Option<PixelPass>> active = LensFlare.Pass(dark with { Hotspot = Some(-2f) }, input, context);

        Assert.Equal(Some(DarkroomReason.Lights), Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<Option<PixelPass>>.Fail>(active).Error).Reason);
    }

    [Fact]
    public void ScreenFlareUsesImageCoordinatesAndNeverDemandsOcclusionGeometry() {
        FlareSource source = FlareSource.Default with { Position = new Vector2(0.25f, 0.75f), Occlusion = true };

        (LightAnchor anchor, Option<PixelPass> depth) = source.Located(Context()).ThrowIfFail().IfNone(static () => throw new InvalidOperationException("Screen anchor missing"));

        Assert.Empty(source.Needs.Guides);
        Assert.Equal(new Vector2(80f, 135f), Assert.IsType<LightAnchor.Screen>(anchor).Position);
        Assert.True(depth.IsNone);
    }

    [Fact]
    public void EdgeLinesWithoutWidthAreAnIdentityButMagnitudeDoesNotDependOnWidth() {
        EdgeDetect lines = EdgeDetect.Default with { Rendering = EdgeRendering.Lines, Width = None };
        PixelPass input = new PixelPass.Frame();

        Assert.True(EdgeDetect.Pass(lines, input, Context()).ThrowIfFail().IsNone);
        EdgeDetect magnitude = lines with { Rendering = EdgeRendering.Magnitude };
        PixelPass.Positional output = Assert.IsType<PixelPass.Positional>(PassOf(magnitude, input, Context()));
        Assert.IsType<PositionalOperation.Premultiply>(output.Operation);
    }

    // --- [QUANTIZATION]

    [Theory]
    [InlineData(1, 2, 2)]
    [InlineData(100, 6, 8)]
    public void CodecPreservesAspectWithNearestEvenTieRoundingAndRoutesQuality(int quality, int codedLines, int codedWidth) {
        CodecDamage state = CodecDamage.Default with { Quality = quality, Coded = Some(codedLines), Generations = 3, ColorType = JpegColor.Ratio444 };
        PassContext context = Context() with { Extent = PixelExtent.Validated(5, 4).ThrowIfFail() };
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
        Assert.Equal(Transfer.Gamma.Srgb, jpeg.Encoding);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public void InvalidCodecQualityIsRejected(int quality)
        => ImagingFault(CodecDamage.Pass(CodecDamage.Default with { Quality = quality }, new PixelPass.Frame(), Context()), ImagingReason.Range);

    [Fact]
    public void CodecRejectsInvalidCodedHeightBeforeQuantizing()
        => ImagingFault(CodecDamage.Pass(CodecDamage.Default with { Coded = Some(0) }, new PixelPass.Frame(), Context()), ImagingReason.Range);

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void PosterizeRejectsFewerThanTwoLevels(int levels)
        => ImagingFault(Posterize.Pass(Posterize.Default with { Levels = levels }, new PixelPass.Frame(), Context()), ImagingReason.Range);

    [Fact]
    public void PosterizeUsesMaximumCodeOneBelowTheLevelsAndPixelScaledDitherCell() {
        Posterize state = new(5, 0.375f, 0.625f) { DitherCell = Some(ShortSideLength.Create(0.125f)) };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Quantized output = Assert.IsType<PixelPass.Quantized>(PassOf(state, input, Context()));
        QuantizationScheme.Posterized quantized = Assert.IsType<QuantizationScheme.Posterized>(output.Scheme);

        Assert.Same(input, output.Input);
        Assert.Equal(4f, quantized.Levels.MaxCode);
        Assert.Equal(0.375f, quantized.PreserveHue);
        Assert.Equal(0.625f, quantized.Amount);
        Assert.Equal(22.5f, quantized.Cell);
    }

    // --- [WARPING]

    [Theory]
    [InlineData(0, 1f)]
    [InlineData(-1, 1f)]
    [InlineData(3, 0f)]
    [InlineData(3, float.PositiveInfinity)]
    [InlineData(3, float.NaN)]
    public void KaleidoscopeRejectsInvalidMirrorCountsAndZoom(int mirrors, float zoom)
        => ImagingFault(Kaleidoscope.Pass(Kaleidoscope.Default with { Mirrors = mirrors, Zoom = zoom }, new PixelPass.Frame(), Context()), ImagingReason.Range);

    [Fact]
    public void KaleidoscopeConvertsRotationToRadiansAndPreservesOffCenterMirrorPlacement() {
        Kaleidoscope state = Kaleidoscope.Default with { Mirrors = 1, Rotation = Angle.FromDegrees(270), Center = new Vector2(0.2f, 0.7f), Zoom = 2.5f };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Warped output = Assert.IsType<PixelPass.Warped>(PassOf(state, input, Context()));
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
        PassContext context = Context();
        Assert.True(CornerPin.Pass(CornerPin.Default, input, context).ThrowIfFail().IsNone);
        ImagingFault(CornerPin.Pass(CornerPin.Default with { TopRight = Vector2.One, BottomRight = Vector2.UnitX }, input, context), ImagingReason.Degenerate);
    }

    [Fact]
    public void CornerPinInverseHomographyMapsAQuadBackToTheFullSourceRectangle() {
        CornerPin state = CornerPin.Default with { TopLeft = new(0.2f, 0.1f), TopRight = new(0.85f, 0.15f), BottomRight = new(0.95f, 0.9f), BottomLeft = new(0.12f, 0.82f) };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Warped output = Assert.IsType<PixelPass.Warped>(PassOf(state, input, Context()));
        CoordinateMap.Planar map = Assert.IsType<CoordinateMap.Planar>(Assert.Single(output.Samples).Map);

        Assert.Same(input, output.Input);
        Assert.All(Seq((new Vector2(64f, 18f), Vector2.Zero), (new Vector2(272f, 27f), new Vector2(320f, 0f)),
            (new Vector2(304f, 162f), new Vector2(320f, 180f)), (new Vector2(38.4f, 147.6f), new Vector2(0f, 180f))), pair => {
                Vector4 homogeneous = Vector4.Transform(new Vector4(pair.Item1, 0f, 1f), map.Homography);
                Vector2 source = new Vector2(homogeneous.X, homogeneous.Y) / homogeneous.W;
                Assert.InRange(Vector2.Distance(source, pair.Item2), 0f, 0.002f);
            });
    }

    // --- [GLYPHS]

    [Theory]
    [InlineData("")]
    [InlineData("aa")]
    [InlineData("A\n")]
    [InlineData("A\u2028")]
    public void GlyphCellsRejectEmptyRepeatedAndNonprintingGraphemes(string characters)
        => ImagingFault(GlyphCells.Pass(GlyphCells.Default with { Characters = characters }, new PixelPass.Frame(), Context()), ImagingReason.Range);

    [Fact]
    public void GlyphCellsPreserveUnicodeGraphemesFontAndPixelPitchInTheirAtlas() {
        GlyphCells state = GlyphCells.Default with { Characters = " A\u0301😀", Font = GlyphFont.Courier, Size = ShortSideLength.Create(0.125f), Seed = 83 };
        PixelPass input = new PixelPass.Frame();
        PixelPass.Generated output = Assert.IsType<PixelPass.Generated>(PassOf(state, input, Context()));
        ProceduralField.GlyphTiles glyphs = Assert.IsType<ProceduralField.GlyphTiles>(output.Field);

        Assert.Same(input, glyphs.Input);
        Assert.Equal([" ", "A\u0301", "😀"], glyphs.Atlas.Elements, StringComparer.Ordinal);
        Assert.Equal("Courier", glyphs.Atlas.Font);
        Assert.Equal(22.5d, glyphs.Atlas.Cell);
        Assert.Equal(23, glyphs.Atlas.Side);
        Assert.Equal(2, glyphs.Atlas.Columns);
        Assert.Equal(83, glyphs.Seed.Seed);
    }

    // --- [ARRANGEMENT]

    private static PassContext Context() => ChainScene.Default.Context(PixelExtent.Validated(320, 180).ThrowIfFail(), [], None, new GaussLegendreRule(-1d, 1d, 4));

    private static PixelPass PassOf<T>(T state, PixelPass input, PassContext context) where T : IPixelStage<T>
        => T.Pass(state, input, context).ThrowIfFail().IfNone(static () => throw new InvalidOperationException($"Expected a pass from {typeof(T).Name}"));

    private static void ImagingFault<T>(Fin<T> result, ImagingReason expected)
        => Assert.Equal(Some(expected), Assert.IsType<Fault<ImagingReason>>(Assert.IsType<Fin<T>.Fail>(result).Error).Reason);
}
