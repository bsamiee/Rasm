using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

public sealed class EffectFamilyTests(Fixtures fixtures) {

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    public void NonpositiveScanlineCountsAreRefused(int count) {
        Assert.False(ScanLines.TryCreate(count, out _, out Fault<ImagingReason>? fault));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(fault).Reason);
    }

    [Fact]
    public void TurningOffEveryTubeComponentPreservesTheOriginalPicture() {
        CrtDisplay neutral = CrtDisplay.Default with { MaskStrength = 0f, ScanlineDepth = 0f, Collapse = 0f, Curvature = 0f, Glow = None };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context() with { Time = Some(NodaTime.Duration.FromSeconds(2)) };
        Assert.True(neutral.Pass(input, context).ThrowIfFail().IsNone);
    }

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
            .Pass(new PixelPass.Frame(), EffectChainTests.Context()).ThrowIfFail().IsNone);

    [Theory]
    [InlineData(2, 2)]
    [InlineData(6, 8)]
    public void AnAspectRatioHalfwayBetweenTwoCodedWidthsRoundsToTheEvenWidth(int lines, int width) {
        CodecDamage codec = CodecDamage.Default with { Coded = Some(ScanLines.Create(lines)) };
        EffectContext context = EffectChainTests.Context() with { Extent = PixelExtent.Validated(5, 4).ThrowIfFail() };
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
        => _ = Expect.FailedReason((CodecDamage.Default with { Quality = quality }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    [Fact]
    public void DisabledFlareDoesNotDemandSceneLightsButActiveSunFlareDoes() {
        LensFlare dark = LensFlare.Default with { Source = new FlareSource.Sun(), Hotspot = None, Starburst = None, Bar = None, Ring = None, Ghosts = None };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context();

        Assert.True(dark.Pass(input, context).ThrowIfFail().IsNone);
        Assert.Empty(dark.Needs.Guides);
        Assert.Equal(dark.Source, Expect.FailedReason((dark with { Hotspot = Some(-2f) }).Pass(input, context), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void ScreenFlareUsesImageCoordinatesAndNeverDemandsOcclusionGeometry() {
        FlareSource source = new FlareSource.Point(new Vector2(0.25f, 0.75f)) { Occlusion = true };

        (LightAnchor anchor, Option<PixelPass> depth) = source.Located(EffectChainTests.Context()).ThrowIfFail()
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
    public void LinesOfNoWidthLeaveThePictureUnchanged() {
        EdgeDetect lines = EdgeDetect.Default with { Rendering = new EdgeRendering.Lines { Width = None } };
        PixelPass input = new PixelPass.Frame();

        Assert.True(lines.Pass(input, EffectChainTests.Context()).ThrowIfFail().IsNone);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void PosterizeRejectsFewerThanTwoLevels(int levels)
        => _ = Expect.FailedReason((Posterize.Default with { Levels = levels }).Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);

    [Fact]
    public async Task AZeroDisplacementDoesNotReadItsImageButAnActiveDisplacementReportsTheMissingFile() {
        string file = await fixtures.PathAsync("missing.png");
        MapDisplacement.Displaced still = new(MapReading.Gradient) { Source = Some(file) };
        PixelPass input = new PixelPass.Frame();

        EffectGraph inactive = await EffectChain.Validated([EffectSamples.Entry<MapDisplacement>(still)]).ThrowIfFail()
            .Graph(input, EffectChainTests.Context(), EffectFiles.Create()).RunAsync(TestContext.Current.CancellationToken);
        Assert.Same(input, inactive.Root);

        IO<EffectGraph> active = EffectChain.Validated([EffectSamples.Entry<MapDisplacement>(still with { Amount = new Vector2(0.1f, -0.2f) })]).ThrowIfFail()
            .Graph(input, EffectChainTests.Context(), EffectFiles.Create());
        Assert.Equal<object>((file, file), (await Expect.FailReasonAsync(active, ImagingReason.Unreadable)).Subject);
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
    public void AnUnchangedCornerPinDoesNotResampleThePicture() {
        PixelPass input = new PixelPass.Frame();
        EffectContext context = EffectChainTests.Context();

        Assert.True(new CornerPin().Pass(input, context).ThrowIfFail().IsNone);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PinningAndUnpinningMapOppositeSidesOfTheSamePerspective(bool inverse) {
        CornerPin state = new(inverse) {
            TopLeft = Corner(0.2f, 0.1f), TopRight = Corner(0.85f, 0.15f),
            BottomRight = Corner(0.95f, 0.9f), BottomLeft = Corner(0.12f, 0.82f),
        };
        EffectResult.Movement motion = Assert.IsType<EffectResult.Movement>(Assert.Single(state.Pass(new PixelPass.Frame(), EffectChainTests.Context()).ThrowIfFail().ToSeq()));
        CoordinateMap.Planar map = Assert.IsType<CoordinateMap.Planar>(Assert.Single(motion.Samples).Map);
        (Vector2 Quad, Vector2 Frame)[] corners = [
            (new(64f, 18f), Vector2.Zero), (new(272f, 27f), new(320f, 0f)),
            (new(304f, 162f), new(320f, 180f)), (new(38.4f, 147.6f), new(0f, 180f)),
        ];

        Assert.All(corners, pair => {
            (Vector2 from, Vector2 to) = inverse ? (pair.Frame, pair.Quad) : pair;
            Vector4 projected = Vector4.Transform(new Vector4(from, 0f, 1f), map.Homography);
            Expect.Close(to, new Vector2(projected.X, projected.Y) / projected.W, 0.002d, static (a, b) => Vector2.Distance(a, b));
        });
    }

    private static UnitPoint Corner(float x, float y) => new(Fraction.Clamped(x), Fraction.Clamped(y));

    [Fact]
    public void AScatterWithRoomForItsFirstLevelStillRefusesAnOversizedLastLevel() {
        Scatter scatter = new(ShortSideLength.Create(0.01f), ShortSideLength.Create(0.005f)) { Growth = 2f, Levels = 4 };
        Fin<PointScatter> placed = EffectChainTests.Context().Scattered(new PixelPass.Frame(), scatter, NoiseSequence.ParticleField, NodaTime.Duration.Zero);
        Expect.FailedReason(placed, ImagingReason.Range);
    }

    [Fact]
    public void HeatingABlackbodyIncreasesBlueRelativeToRed() {
        RampTable glow = new Blackbody(UnitsNet.Temperature.FromKelvins(1800d), UnitsNet.Temperature.FromKelvins(6200d)).Glow(Gamut.StandardRgb).ThrowIfFail();
        Assert.All(glow.Samples.Zip(glow.Samples.Skip(1)), static pair =>
            Assert.True(pair.First.Z * pair.Second.X <= pair.Second.Z * pair.First.X + 1e-5f));
        Assert.True(glow.Samples[0].X > 2f * glow.Samples[0].Y);
        Assert.True(glow.Samples[^1].Z / glow.Samples[^1].X > glow.Samples[0].Z / glow.Samples[0].X);
    }

    [Fact]
    public void LightningAcceptsEveryBranchCountItsEditorOffers() {
        Property<Lightning, int> branches = Property.Of(static (Lightning state) => state.Branches);
        int most = (1 << ProceduralField.Bolt.Levels) - 1;

        Assert.True(branches.Written(Lightning.Default, most).ThrowIfFail().Pass(new PixelPass.Frame(), EffectChainTests.Context()).IsSucc);
        _ = Expect.FailedReason(branches.Written(Lightning.Default, most + 1), UIReason.Range);
    }

    [Fact]
    public void CurvatureShapesItsSharpAreaWiderThanTallByItsAspect() {
        EffectResult.Picture picture = Assert.IsType<EffectResult.Picture>(Assert.Single(new Defocus.Curvature(Aspect: 2f).Pass(new PixelPass.Frame(), EffectChainTests.Context()).ThrowIfFail().ToSeq()));
        ImageFilter.BokehGather gather = Assert.IsType<ImageFilter.BokehGather>(Assert.IsType<PixelPass.Filtered>(picture.Pass).Filter);
        DistanceField.Ellipse sharp = Assert.IsType<DistanceField.Ellipse>(Assert.IsType<ProceduralField.Focus>(Assert.IsType<PixelPass.Generated>(gather.Radius).Field).Region);

        Assert.Equal(2f, sharp.Half.X / sharp.Half.Y, 1e-6f);
    }

    [Fact]
    public void AnUnphysicalStarSpectrumIsRefusedRatherThanThrown()
        => _ = Expect.FailedReason((Starfield.Default with { Spectrum = new Blackbody(UnitsNet.Temperature.FromKelvins(0d), UnitsNet.Temperature.FromKelvins(0d)) })
            .Pass(new PixelPass.Frame(), EffectChainTests.Context()), ImagingReason.Range);
}
