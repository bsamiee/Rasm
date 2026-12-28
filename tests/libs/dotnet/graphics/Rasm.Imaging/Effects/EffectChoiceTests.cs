using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectChoiceTests(Fixtures fixtures) {

    // --- [SETTINGS]

    [Fact]
    public void ExposurePreviewsOfferEvenStopsWithoutChangingTheMaskOrMix() {
        Effect<SceneExposure> held = EffectSamples.Entry(new SceneExposure(7f)) with { Mix = 0.375f, Where = Coverage.Shadows, Blend = BlendingMode.Screen };
        Seq<Effect> strip = held.Of.Around(held, 5);

        Assert.Equal<float>([-4f, -2f, 0f, 2f, 4f], strip.Select(static entry => Assert.IsType<Effect<SceneExposure>>(entry).State.Stops));
        Assert.All(strip, sample => Assert.Equal((held.Id, held.Mix, held.Where, held.Blend), (sample.Id, sample.Mix, sample.Where, sample.Blend)));
    }

    [Fact]
    public void BlurPreviewsSpanSharpToTheUsualLargestRadiusAndKeepTheRadiusCoverage() {
        Varying<ShortSideLength> radius = new(ShortSideLength.Create(0.0125f)) { Follows = Some(Coverage.Far), Least = 0.5f };
        Effect<Defocus> entry = EffectSamples.Entry<Defocus>(new Defocus.Uniform { Radius = radius });
        Seq<Effect> previews = entry.Of.Around(entry, 3);

        Assert.Equal([0f, 0.025f, 0.05f], previews.Map(static sample => {
            Defocus state = Assert.IsType<Effect<Defocus>>(sample).State;
            Assert.Equal(Some(Coverage.Far), state.Radius.Follows);
            Assert.Equal(0.5f, state.Radius.Least);
            return (float)state.Radius.Value;
        }), static (expected, actual) => float.Abs(expected - actual) < 1e-6f);
    }

    [Fact]
    public void PreviewsOfAnEffectWithNoMainSettingSweepItsMixAndKeepItsState() {
        Effect<CornerPin> held = EffectSamples.Entry(CornerPin.Default) with { Mix = 0.25f };
        Seq<Effect> previews = held.Of.Around(held, 3);

        Assert.Equal<float>([0f, 0.5f, 1f], previews.Map(static sample => sample.Mix));
        Assert.All(previews, sample => Assert.Equal((held.Id, held.State), (sample.Id, Assert.IsType<Effect<CornerPin>>(sample).State)));
    }

    [Fact]
    public void ASettingForAnotherKindCannotEditACompatibleNumericField() {
        Property<Effect, float> stops = Effect.Setting(static (SceneExposure effect) => effect.Stops);
        Effect field = EffectSamples.Entry(new Levels(White: 1f));

        Assert.True(stops.Read(field).IsNone);
        Assert.Equal(field.Kind.Key, Assert.IsType<string>(Expect.FailedReason(stops.Written(field, 0.5f), ImagingReason.Mismatch).Subject));
    }

    [Fact]
    public void ClearAirNeedsNeitherCameraNorDepthAndLeavesThePictureUntouched() {
        Picture input = new Picture.Frame();
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry<Fog>(new Fog.Depth { Density = 0f })]).ThrowIfFail();
        EffectGraph graph = chain.Graph(input, EffectSamples.Context(), EffectFiles.Create()).Run();

        Assert.Same(input, graph.Root);
        Assert.Empty(chain.Needs.Guides);
    }

    // --- [COVERAGE]

    public static TheoryData<MaskOperation, string, string> InvertedSubjectLayers
        => new() {
            { MaskOperation.Add, "Oak and the background", "on Oak and more" },
            { MaskOperation.Subtract, "Oak except the background", "on Oak with exceptions" },
            { MaskOperation.Multiply, "Oak in the background", "on Oak in part" },
        };

    [Theory]
    [MemberData(nameof(InvertedSubjectLayers), DisableDiscoveryEnumeration = true)]
    public void CoverageNamesKeepTheOwnerAndTheSenseOfEachLayerOperation(MaskOperation operation, string title, string brief) {
        Guid objectId = Guid.NewGuid();
        Coverage area = new(new CoverageSource.Objects([objectId]), new CoverageLayer(new CoverageSource.Subject()) { Operation = operation, Inverted = true });
        Option<string> Owner(Guid id) => id == objectId ? Some("Oak") : None;

        Assert.Equal((title, brief), (area.Title(Owner, static length => length.ToString()), area.Title(Owner, static length => length.ToString(), brief: true)));
    }

    [Fact]
    public void AMissingSecondGuideRefusesTheWholeMaskAndNamesTheMissingPlane() {
        Picture input = new Picture.Frame();
        Coverage area = new(new CoverageSource.Subject(), CoverageSource.Distance.Default);
        EffectContext context = EffectSamples.Context() with { Subject = Some(input) };

        Assert.Equal(GuideRole.Depth, Expect.FailedReason(area.Plane(input, context), ImagingReason.Missing).Subject);
    }

    // --- [LATTICES]

    [Fact]
    public async Task ARelocatedUnreadableGradeIdentifiesBothTheSavedReferenceAndTheFileToRepair() {
        string path = await fixtures.PathAsync($"lost{LutFormat.Cube.Extension}");
        string reference = Path.Join("looks", Path.GetFileName(path));
        EffectFiles files = EffectFiles.Create() with { Resolve = _ => IO.pure(path) };
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(ColorLut.Default with { Lut = Some(reference) }, EffectStage.Display)]).ThrowIfFail();

        IO<EffectGraph> refused = chain.Graph(new Picture.Frame(), EffectSamples.Context(), files);
        Assert.Equal((reference, path), Assert.IsType<(string, string)>((await Expect.FailReasonAsync(refused, ImagingReason.Unreadable)).Subject));
    }

    [Fact]
    public void EveryDisplayEncodingALatticeBakeWritesCanBeReadBackIncludingBothRangesOfPqAndHlg() {
        Domain<Transfer> reading = Property.Of(static (LutInput.Encoded state) => state.Transfer).Domain(LutInput.Encoded.Default);
        Domain<Transfer> writing = Property.Of(static (EffectLut state) => state.Transfer).Domain(new EffectLut());
        ImmutableHashSet<Transfer> written = [.. Assert.IsType<Domain<Transfer>.Offered>(writing).Items];

        ImmutableHashSet<Transfer> displayed = [.. new[] { DynamicRange.Standard, DynamicRange.High }
            .SelectMany(static range => new Transfer[] { Transfer.Pq.Of(range).ThrowIfFail(), Transfer.Hlg.Of(range).ThrowIfFail() })];
        ImmutableHashSet<Transfer> read = [.. Assert.IsType<Domain<Transfer>.Offered>(reading).Items];

        Assert.Subset(written, displayed);
        Assert.Subset(read, written);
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
    public void LatticeEditingStopsAtTheLastCubeThatFitsTheSuppliedCanvas() {
        Property<EffectLut, int> size = Property.Of(static (EffectLut table) => table.Size);
        EffectLut table = new EffectLut().BoundedBy(PixelExtent.Validated(16_384, 16_384).ThrowIfFail());

        Assert.Equal((645, 2), (size.Written(table, 645).ThrowIfFail().Size, size.Written(table, 2).ThrowIfFail().Size));
        _ = Expect.FailedReason(size.Written(table, 646), EditingReason.Range);
        _ = Expect.FailedReason(size.Written(table, 1), EditingReason.Range);
    }
}
