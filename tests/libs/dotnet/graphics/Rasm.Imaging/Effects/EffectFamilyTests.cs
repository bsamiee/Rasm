using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Effects.Video;
using Rasm.Imaging.Effects.Warping;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Rasm.Skia;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectFamilyTests(Fixtures fixtures) {
    private static readonly CrtDisplay s_darkTube = CrtDisplay.Default with { MaskStrength = 0f, ScanlineDepth = 0f, Collapse = 0f, Curvature = 0f, Glow = None };

    // --- [SIGNALS]

    [Fact]
    public void ScanlineCountsStartAtOne() {
        Assert.True(ScanLines.TryCreate(1, out _, out _));
        _ = Expect.FailedReason(ScanLines.TryCreate(0, out _, out Fault<ImagingReason>? fault), fault, ImagingReason.Range);
    }

    public static TheoryData<CrtDisplay, bool> Tubes
        => new() {
            { s_darkTube, false },
            { s_darkTube with { MaskStrength = 0.22f }, true },
            { s_darkTube with { ScanlineDepth = 0.55f }, true },
            { s_darkTube with { Collapse = 0.25f }, true },
            { s_darkTube with { PhosphorFade = 1f }, true },
            { s_darkTube with { Misalignment = Vector3.UnitX }, true },
            { s_darkTube with { Glow = Some(ShortSideLength.Create(0.01f)) }, true },
            { s_darkTube with { Curvature = 0.05f }, true },
        };

    [Theory]
    [MemberData(nameof(Tubes), DisableDiscoveryEnumeration = true)]
    public void EachTubeComponentAloneRedrawsThePictureAndNoneLeavesItUntouched(CrtDisplay tube, bool draws)
        => Assert.Equal(draws, tube.Pass(new PixelPass.Frame(), EffectSamples.Context()).ThrowIfFail().IsSome);

    [Theory]
    [InlineData(0.4f, 0f)]
    [InlineData(0f, 0.8f)]
    public void AnalogVideoWithEitherSnowFactorAbsentAndNoOtherNoiseIsAnIdentity(float snow, float density)
        => Assert.True((AnalogVideo.Default with {
            Sync = AnalogSync.Default,
            Luma = AnalogLuma.Default,
            Chroma = AnalogChroma.Default,
            Noise = AnalogNoise.Default,
            Snow = AnalogSnow.Default with { Amount = snow, Density = density },
        })
            .Pass(new PixelPass.Frame(), EffectSamples.Context()).ThrowIfFail().IsNone);

    [Theory]
    [InlineData(2, 2)]
    [InlineData(6, 8)]
    public void AnAspectRatioHalfwayBetweenTwoCodedWidthsRoundsToTheEvenWidth(int lines, int width) {
        Assert.True(ScanLines.TryCreate(lines, out ScanLines? scanLines));
        CodecDamage codec = CodecDamage.Default with { Coded = Some(scanLines) };
        EffectContext context = EffectSamples.Context() with { Extent = PixelExtent.Validated(5, 4).ThrowIfFail() };
        EffectResult.Picture picture = Assert.IsType<EffectResult.Picture>(Assert.Single(codec.Pass(new PixelPass.Frame(), context).ThrowIfFail().ToSeq()));
        PixelPass.Quantized output = Assert.IsType<PixelPass.Quantized>(picture.Pass);
        QuantizationScheme.Jpeg jpeg = Assert.IsType<QuantizationScheme.Jpeg>(output.Scheme);
        PixelExtent coded = Assert.Single(jpeg.Coded.ToSeq());
        Assert.Equal((width, lines), (coded.Width, coded.Height));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public void InvalidCodecQualityIsRejected(int quality)
        => _ = Expect.FailedReason((CodecDamage.Default with { Quality = quality }).Pass(new PixelPass.Frame(), EffectSamples.Context()), ImagingReason.Range);

    [Theory]
    [InlineData(1)]
    [InlineData(100)]
    public void CodecQualityAtEitherEndOfItsRangeIsAccepted(int quality) => Assert.True((CodecDamage.Default with { Quality = quality }).Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);

    [Fact]
    public void ACodecPassCountStartsAtZeroResizingAlone() {
        Fin<Option<EffectResult>> negative = (CodecDamage.Default with { Generations = -1 }).Pass(new PixelPass.Frame(), EffectSamples.Context());

        Assert.True((CodecDamage.Default with { Generations = 0 }).Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);
        Assert.Equal(-1, Expect.FailedReason(negative, ImagingReason.Range).Subject);
    }

    // --- [LIGHT]

    [Fact]
    public void DisabledFlareDoesNotDemandSceneLightsButActiveSunFlareDoes() {
        LensFlare dark = LensFlare.Default with { Source = new FlareSource.Sun(), Hotspot = None, Starburst = None, Bar = None, Ring = None, Ghosts = None };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectSamples.Context();

        Assert.True(dark.Pass(input, context).ThrowIfFail().IsNone);
        Assert.Empty(dark.Needs.Guides);
        Assert.Equal(dark.Source, Expect.FailedReason((dark with { Hotspot = Some(-2f) }).Pass(input, context), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void ScreenFlareUsesImageCoordinatesAndNeverDemandsOcclusionGeometry() {
        FlareSource source = new FlareSource.Point(new Vector2(0.25f, 0.75f)) { Occlusion = true };

        (LightAnchor anchor, Option<PixelPass> depth) = source.Located(EffectSamples.Context()).ThrowIfFail()
            .IfNone(static () => throw new InvalidOperationException("Screen anchor missing"));

        Assert.Empty(source.Needs.Guides);
        Assert.Equal(new Vector2(80f, 135f), Assert.IsType<LightAnchor.Screen>(anchor).Position);
        Assert.True(depth.IsNone);
    }

    [Fact]
    public void OnlyActiveRaysRequestTheirSourceAndDestinationMattes() {
        Guid light = Guid.NewGuid();
        Guid owner = Guid.NewGuid();
        Effect rays = EffectSamples.Entry(LightRays.Default with {
            Source = new FlareSource.Light(light) { Occlusion = false },
            From = new CoverageSource.Objects([owner]),
        }) with { Where = new CoverageSource.Subject() };
        Effect suppressed = EffectSamples.Entry(GeometryOutline.Default) with { Mix = 0f };
        EffectNeeds needs = EffectChain.Validated([suppressed, rays]).ThrowIfFail().Needs;

        Assert.Equal(light, Assert.Single(needs.Lights));
        Assert.Equal(owner, Assert.Single(needs.Owners));
        Assert.Equal(GuideRole.ObjectId, Assert.Single(needs.Guides));
        Assert.True(needs.Subject);
    }

    [Fact]
    public void HeatingABlackbodyIncreasesBlueRelativeToRed() {
        RampTable glow = new Blackbody(UnitsNet.Temperature.FromKelvins(1800d), UnitsNet.Temperature.FromKelvins(6200d)).Glow(Gamut.StandardRgb).ThrowIfFail();

        Assert.All(glow.Samples.Zip(glow.Samples.Skip(1)), static pair =>
            Assert.True(pair.First.Z * pair.Second.X <= pair.Second.Z * pair.First.X + 1e-5f));
    }

    [Fact]
    public void AnEvenlyWarmGlowIsCenteredOnTheMiredMidpointOfItsEnds() {
        RampTable glow = new Blackbody(UnitsNet.Temperature.FromKelvins(1800d), UnitsNet.Temperature.FromKelvins(6200d)).Glow(Gamut.StandardRgb).ThrowIfFail();
        Vector4 middle = glow.Samples[glow.Samples.Length / 2];
        Chromaticity planck = new Unicolour(Gamut.StandardRgb.Configuration, new Wacton.Unicolour.Temperature(2d / (1d / 1800d + 1d / 6200d))).Chromaticity;

        Expect.Close(planck, new Unicolour(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, middle.X, middle.Y, middle.Z).Chromaticity, 1e-4d,
            static (expected, actual) => double.Hypot(expected.X - actual.X, expected.Y - actual.Y));
    }

    [Fact]
    public void LightningAcceptsEveryBranchCountItsEditorOffers() {
        Property<Lightning, int> branches = Property.Of(static (Lightning state) => state.Branches);
        const int Most = (1 << ProceduralField.Bolt.Levels) - 1;

        Assert.True(branches.Written(Lightning.Default, Most).ThrowIfFail().Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);
        _ = Expect.FailedReason(branches.Written(Lightning.Default, Most + 1), SkiaReason.Range);
    }

    [Fact]
    public void AnUnphysicalStarSpectrumIsRefusedRatherThanThrown()
        => _ = Expect.FailedReason((Starfield.Default with { Spectrum = new Blackbody(UnitsNet.Temperature.FromKelvins(0d), UnitsNet.Temperature.FromKelvins(0d)) })
            .Pass(new PixelPass.Frame(), EffectSamples.Context()), ImagingReason.Range);

    // --- [STYLIZATION]

    [Fact]
    public void LinesOfNoWidthLeaveThePictureUnchanged() {
        EdgeDetect lines = EdgeDetect.Default with { Rendering = new EdgeRendering.Lines { Width = None } };
        PixelPass input = new PixelPass.Frame();

        Assert.True(lines.Pass(input, EffectSamples.Context()).ThrowIfFail().IsNone);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void PosterizeRejectsFewerThanTwoLevels(int levels)
        => _ = Expect.FailedReason((Posterize.Default with { Levels = levels }).Pass(new PixelPass.Frame(), EffectSamples.Context()), ImagingReason.Range);

    [Fact]
    public void PosterizeAcceptsTwoLevels() => Assert.True((Posterize.Default with { Levels = 2 }).Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);

    [Fact]
    public void PosterizeEditsReachEveryLevelCountItsPassAccepts() {
        Property<Posterize, int> levels = Property.Of(static (Posterize state) => state.Levels);

        Assert.True(levels.Written(Posterize.Default, 257).ThrowIfFail().Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);
        _ = Expect.FailedReason(levels.Written(Posterize.Default, 1), SkiaReason.Range);
    }

    [Fact]
    public void AScatterWithRoomForItsFirstLevelStillRefusesAnOversizedLastLevel() {
        Scatter scatter = new(ShortSideLength.Create(0.01f), ShortSideLength.Create(0.005f)) { Levels = 4 };
        Fin<PointScatter> Placed(float growth) => EffectSamples.Context().Scattered(new PixelPass.Frame(), scatter with { Growth = growth }, NoiseSequence.ParticleField, NodaTime.Duration.Zero);

        Assert.True(Placed(1.25f).IsSucc);
        Assert.Equal((scatter.Size.Value, scatter.Spacing, scatter.Levels, 1f), Expect.FailedReason(Placed(1.3f), ImagingReason.Range).Subject);
    }

    [Fact]
    public void CurvatureShapesItsSharpAreaWiderThanTallByItsAspect() {
        EffectResult.Picture picture = Assert.IsType<EffectResult.Picture>(
            Assert.Single(new Defocus.Curvature(Aspect: 2f).Pass(new PixelPass.Frame(), EffectSamples.Context()).ThrowIfFail().ToSeq()));
        ImageFilter.BokehGather gather = Assert.IsType<ImageFilter.BokehGather>(Assert.IsType<PixelPass.Filtered>(picture.Pass).Filter);
        DistanceField.Ellipse sharp = Assert.IsType<DistanceField.Ellipse>(Assert.IsType<ProceduralField.Focus>(Assert.IsType<PixelPass.Generated>(gather.Radius).Field).Region);

        Assert.Equal(2f, sharp.Half.X / sharp.Half.Y, 1e-6f);
    }

    // --- [WARPS]

    [Fact]
    public async Task AZeroDisplacementDoesNotReadItsImageButAnActiveDisplacementReportsTheMissingFile() {
        string file = await fixtures.PathAsync("missing.png");
        MapDisplacement.Displaced still = new(MapReading.Gradient) { Source = Some(file) };
        PixelPass input = new PixelPass.Frame();

        EffectGraph inactive = await EffectChain.Validated([EffectSamples.Entry<MapDisplacement>(still)]).ThrowIfFail()
            .Graph(input, EffectSamples.Context(), EffectFiles.Create()).RunAsync(TestContext.Current.CancellationToken);
        Assert.Same(input, inactive.Root);

        IO<EffectGraph> active = EffectChain.Validated([EffectSamples.Entry<MapDisplacement>(still with { Amount = new Vector2(0.1f, -0.2f) })]).ThrowIfFail()
            .Graph(input, EffectSamples.Context(), EffectFiles.Create());
        Assert.Equal((file, file), (await Expect.FailReasonAsync(active, ImagingReason.Unreadable)).Subject);
    }

    [Theory]
    [InlineData(0, 1f)]
    [InlineData(3, 0f)]
    [InlineData(3, float.PositiveInfinity)]
    [InlineData(3, float.NaN)]
    public void KaleidoscopeRejectsInvalidMirrorCountsAndZoom(int mirrors, float zoom)
        => _ = Expect.FailedReason((Kaleidoscope.Default with { Mirrors = mirrors, Zoom = zoom }).Pass(new PixelPass.Frame(), EffectSamples.Context()), ImagingReason.Range);

    [Theory]
    [InlineData(1, 1f)]
    [InlineData(3, float.Epsilon)]
    public void KaleidoscopeAcceptsOneMirrorAndAnyPositiveZoom(int mirrors, float zoom)
        => Assert.True((Kaleidoscope.Default with { Mirrors = mirrors, Zoom = zoom }).Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);

    [Fact]
    public void AnUnchangedCornerPinDoesNotResampleThePicture() {
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectSamples.Context();

        Assert.True(new CornerPin().Pass(input, context).ThrowIfFail().IsNone);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PinningAndUnpinningMapOppositeSidesOfTheSamePerspective(bool inverse) {
        CornerPin state = new(inverse) {
            TopLeft = UnitPoint.Clamped(new(0.2f, 0.1f)), TopRight = UnitPoint.Clamped(new(0.85f, 0.15f)),
            BottomRight = UnitPoint.Clamped(new(0.95f, 0.9f)), BottomLeft = UnitPoint.Clamped(new(0.12f, 0.82f)),
        };
        EffectResult.Movement motion = Assert.IsType<EffectResult.Movement>(Assert.Single(state.Pass(new PixelPass.Frame(), EffectSamples.Context()).ThrowIfFail().ToSeq()));
        CoordinateMap.Planar map = Assert.IsType<CoordinateMap.Planar>(Assert.Single(motion.Samples).Map);
        (Vector2 Quad, Vector2 Frame)[] corners = [
            (new(64f, 18f), Vector2.Zero), (new(272f, 27f), new(320f, 0f)),
            (new(304f, 162f), new(320f, 180f)), (new(38.4f, 147.6f), new(0f, 180f)),
        ];

        Assert.All(corners, pair => {
            (Vector2 from, Vector2 to) = inverse ? (pair.Frame, pair.Quad) : pair;
            Vector4 projected = Vector4.Transform(new Vector4(from, 0f, 1f), map.Homography);
            Expect.Close(to, new Vector2(projected.X, projected.Y) / projected.W, 0.002d);
        });
    }
}
