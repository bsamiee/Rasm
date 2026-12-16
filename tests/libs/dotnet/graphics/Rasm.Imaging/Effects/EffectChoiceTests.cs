using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

public sealed class EffectChoiceTests(Fixtures fixtures) {
    [Fact]
    public void SearchingForBrightnessOffersEvenExposureStopsWithoutChangingTheMaskOrMix() {
        EffectKind<SceneExposure> control = Assert.Single(EffectCatalog.Standard.Kinds
            .OfType<EffectKind<SceneExposure>>(), static kind => kind.Synonyms.Exists(static word => word == "brightness"));
        Effect held = EffectSamples.Entry(new SceneExposure(7f)) with { Mix = 0.375f, Where = Coverage.Shadows, Blend = BlendingMode.Screen };
        Seq<Effect> strip = control.Around(held, 5);

        Assert.Equal<float>([-4f, -2f, 0f, 2f, 4f], strip.Select(static entry => Assert.IsType<Effect<SceneExposure>>(entry).State.Stops));
        Assert.All(strip, sample => Assert.Equal((held.Id, held.Mix, held.Where, held.Blend), (sample.Id, sample.Mix, sample.Where, sample.Blend)));
    }

    [Theory]
    [InlineData(1800, 1200, 60d)]
    [InlineData(600, 900, 30d)]
    public void PreviewingBlurSizesKeepsTheCoverageAndIncludesTheSharpEndpointAtEveryScale(int width, int height, double maximum) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        EffectKind<Defocus> blur = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Defocus>>());
        Varying<ShortSideLength> radius = new(ShortSideLength.Create(0.0125f)) { Follows = Some(Coverage.Far), Least = 0.5f };
        Effect entry = new Effect<Defocus>(Guid.NewGuid(), blur, new Defocus.Uniform { Radius = radius });
        Seq<Effect> previews = blur.Around(entry, 3);

        Assert.Equal<double>([0d, maximum / 2d, maximum], previews.Map(sample => {
            Defocus state = Assert.IsType<Effect<Defocus>>(sample).State;
            Assert.Equal(Some(Coverage.Far), state.Radius.Follows);
            Assert.Equal(0.5f, state.Radius.Least);
            return state.Radius.Value.Pixels(extent);
        }), static (expected, actual) => double.Abs(expected - actual) < 0.001d);
    }

    [Fact]
    public void PixelScalePreviewsChangeGrainIntensityWithoutFadingTheWholeEffect() {
        EffectKind<FilmGrain> grain = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>());
        Effect entry = grain.First with { Mix = 0.25f };
        Seq<Effect> strip = grain.Around(entry, 3);

        Assert.Equal(EffectScale.Fine, grain.Scale);
        Assert.Equal<float>([0f, 0.2f, 0.4f], strip.Map(static preview => Assert.IsType<Effect<FilmGrain>>(preview).State.Intensity));
        Assert.All(strip, static preview => Assert.Equal(0.25f, preview.Mix));
    }

    [Fact]
    public void CoverageNamesKeepTheOwnerAndTheSenseOfASubtractedInvertedLayer() {
        Guid objectId = Guid.NewGuid();
        Coverage area = new(new CoverageSource.Objects([objectId]), new CoverageLayer(new CoverageSource.Subject()) {
            Operation = MaskOperation.Subtract, Inverted = true,
        });
        Option<string> Owner(Guid id) => id == objectId ? Some("Oak") : None;

        Assert.Equal("Oak except the background", area.Title(Owner, static length => length.ToString()));
        Assert.Equal("on Oak and more", area.Title(Owner, static length => length.ToString(), brief: true));
    }

    [Fact]
    public void ABriefTitleCountsMaterialsButNamesBothObjects() {
        Guid oak = Guid.NewGuid();
        Guid ash = Guid.NewGuid();
        Coverage objects = new CoverageSource.Objects([ash, oak]);
        Coverage materials = new CoverageSource.Materials([ash, oak]);
        Option<string> Owner(Guid id) => id == oak ? Some("Oak") : id == ash ? Some("Ash") : None;

        Assert.Equal("on Ash and Oak", objects.Title(Owner, static length => length.ToString(), brief: true));
        Assert.Equal("on 2 materials", materials.Title(Owner, static length => length.ToString(), brief: true));
    }

    [Fact]
    public void AMissingSecondGuideRefusesTheWholeMaskAndNamesTheMissingPlane() {
        PixelPass input = new PixelPass.Frame();
        Coverage area = new(new CoverageSource.Subject(), CoverageSource.Distance.Default);
        EffectContext context = EffectChainTests.Context() with { Subject = Some(input) };

        Assert.Equal<object>(GuideRole.Depth, Expect.FailedReason(area.Plane(input, context), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void ClearAirNeedsNeitherCameraNorDepthAndLeavesThePictureUntouched() {
        PixelPass input = new PixelPass.Frame();
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry<Fog>(new Fog.Depth { Density = 0f })]).ThrowIfFail();
        EffectGraph graph = chain.Graph(input, EffectChainTests.Context(), EffectFiles.Create()).Run();

        Assert.Same(input, graph.Root);
        Assert.Empty(chain.Needs.Guides);
    }

    [Fact]
    public async Task ARelocatedUnreadableGradeIdentifiesBothTheSavedReferenceAndTheFileToRepair() {
        string path = await fixtures.PathAsync($"lost{LutFormat.Cube.Extension}");
        string reference = Path.Join("looks", Path.GetFileName(path));
        EffectFiles files = EffectFiles.Create() with { Resolve = _ => IO.pure(path) };
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(ColorLut.Default with { Lut = Some(reference) }, EffectStage.Display)]).ThrowIfFail();

        IO<EffectGraph> refused = chain.Graph(new PixelPass.Frame(), EffectChainTests.Context(), files);
        Assert.Equal((reference, path), Assert.IsType<(string, string)>((await Expect.FailReasonAsync(refused, ImagingReason.Unreadable)).Subject));
    }

    public static TheoryData<Transfer> DisplayTransfers => new() {
        Transfer.Pq.Of(DynamicRange.Standard).ThrowIfFail(),
        Transfer.Hlg.Of(DynamicRange.Standard).ThrowIfFail(),
        Transfer.Pq.Of(DynamicRange.High).ThrowIfFail(),
        Transfer.Hlg.Of(DynamicRange.High).ThrowIfFail(),
    };

    [Theory]
    [MemberData(nameof(DisplayTransfers))]
    public void TheSameDisplayRangeCanBeChosenOnBothSidesOfALatticeBake(Transfer encoding) {
        Domain<Transfer> reading = Property.Of(static (LutInput.Encoded state) => state.Transfer).Domain(LutInput.Encoded.Default);
        Domain<Transfer> writing = Property.Of(static (EffectLut state) => state.Transfer).Domain(new EffectLut());

        Assert.Contains(encoding, Assert.IsType<Domain<Transfer>.Offered>(reading).Items);
        Assert.Contains(encoding, Assert.IsType<Domain<Transfer>.Offered>(writing).Items);
    }

    [Fact]
    public void AShapedLatticeMayBeSavedAsACubeButNeverAsAOneDimensionalCurve() {
        Domain<LutFormat> formats = Property.Of(static (EffectLut table) => table.Format).Domain(new EffectLut());
        Domain<LutFormat>.Offered offered = Assert.IsType<Domain<LutFormat>.Offered>(formats);

        Assert.Contains(LutFormat.Cube, offered.Items);
        Assert.DoesNotContain(LutFormat.Spi1d, offered.Items);
        Assert.DoesNotContain(LutFormat.SpiMatrix, offered.Items);
    }

    [Fact]
    public void ASettingForAnotherKindCannotEditACompatibleNumericField() {
        Property<Effect, float> stops = Effect.Setting(static (SceneExposure effect) => effect.Stops);
        Effect field = EffectSamples.Entry(new Levels(White: 1f));

        Assert.True(stops.Read(field).IsNone);
        Assert.Equal(field.Kind.Id, Assert.IsType<Guid>(Expect.FailedReason(stops.Written(field, 0.5f), ImagingReason.Mismatch).Subject));
    }

    [Fact]
    public void LatticeEditingStopsAtTheLastCubeThatFitsOneSixteenKTexture() {
        int edge = (int)double.Cbrt(16_384d * 16_384d);
        Property<EffectLut, int> size = Property.Of(static (EffectLut table) => table.Size);
        EffectLut last = size.Written(new EffectLut(), edge).ThrowIfFail();

        Assert.Equal(edge, last.Size);
        Expect.FailedReason(size.Written(last, edge + 1), UIReason.Range);
        Expect.FailedReason(size.Written(last, 1), UIReason.Range);
    }
}
