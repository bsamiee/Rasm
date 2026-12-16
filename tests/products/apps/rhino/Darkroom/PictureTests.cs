using System.Globalization;
using CsCheck;
using Darkroom.Interface;
using Rasm.Drafting;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;

namespace Darkroom.Tests;

public sealed class PictureTests(Fixtures fixtures) {
    [Fact]
    public void AFrameIsTheLargestCenteredRectangleOfItsProportionInEitherOrientation()
        => Gen.Int[1, 8192].Select(Gen.Int[1, 8192], Gen.Int[1, 8], Gen.Int[1, 8]).Sample(static (width, height, wide, tall) => {
            FrameRatio ratio = new FrameRatio.Proportion(wide, tall);
            UnitRect area = Assert.Single(ratio.Area(new System.Drawing.Size(width, height)).ToSeq());
            double across = ((double)(float)area.High.X - (float)area.Low.X) * width;
            double down = ((double)(float)area.High.Y - (float)area.Low.Y) * height;

            Assert.Equal(1f, (float)area.Low.X + (float)area.High.X, 1e-6f);
            Assert.Equal(1f, (float)area.Low.Y + (float)area.High.Y, 1e-6f);
            Assert.True(across == width || down == height);
            Assert.Equal(across * tall, down * wide, 1e-6 * (width * tall + height * wide));
        });

    [Fact]
    public void PaperFramesUseTheRegionsSheetsAndRoundOnlyAfterRotatingAtTheRequestedResolution() {
        Seq<FrameRatio.Paper> metric = FrameRatio.Regional(new RegionInfo("DE"));
        Seq<FrameRatio.Paper> imperial = FrameRatio.Regional(new RegionInfo("US"), 144d);
        FrameRatio.Paper a2 = Assert.Single(metric, static paper => paper.Size == SheetSize.Standard.A2) with { Orientation = SheetOrientation.Landscape };
        FrameRatio.Paper arch = Assert.Single(imperial, static paper => paper.Size == SheetSize.Standard.ArchD) with { Orientation = SheetOrientation.Portrait };

        Assert.DoesNotContain(metric, static paper => paper.Size == SheetSize.Standard.ArchD);
        Assert.DoesNotContain(imperial, static paper => paper.Size == SheetSize.Standard.A2);
        Assert.Equal((7016, 4961), (a2.Pixels.Width, a2.Pixels.Height));
        Assert.Equal((24 * 144, 36 * 144), (arch.Pixels.Width, arch.Pixels.Height));
    }

    [Fact]
    public void HoveringDoesNotDuplicateAnEditedFilmButEachClickMakesAnIndependentCopyInItsOwnStage() {
        EffectKind<SceneExposure> light = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        EffectKind<Posterize> print = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>());
        Effect formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        EffectChain start = EffectChain.Validated([formation]).ThrowIfFail();
        EffectChain preview = EffectRows.Tried(start, light).ThrowIfFail();
        Assert.Equal(1f, Assert.Single(preview.Effects.OfType<Effect<SceneExposure>>()).State.Stops);

        Gen.Bool.Array[1, 16].Sample(choices => {
            Effect<SceneExposure> held = new(Guid.NewGuid(), light, new SceneExposure(-2f));
            EffectChain edited = EffectChain.Validated([held, formation]).ThrowIfFail();
            EffectChain clicked = choices.Append(true).Append(false).Append(false).Aggregate(edited, (stack, scene) =>
                EffectRows.Inserted(stack, scene ? light : print).ThrowIfFail());
            Assert.Equal(clicked.Effects, EffectRows.Tried(clicked, light).ThrowIfFail().Effects);
            Assert.Equal(held, clicked.Effects[0]);
            Assert.Distinct(clicked.Effects.Map(static effect => effect.Id));
            Assert.Equal(choices.Count(static scene => scene) + 2, clicked.Effects.TakeWhile(static film => film is Effect<SceneExposure>).Count);
            Assert.Equal(formation, clicked.Effects[choices.Count(static scene => scene) + 2]);
            Assert.Equal(choices.Count(static scene => !scene) + 2, clicked.Effects.OfType<Effect<Posterize>>().Count());
            Assert.Equal(choices.Length + 5, clicked.Effects.Count);
        });
    }

    [Fact]
    public async Task FinerHalvesTheSpacingOfTheFiveBandsWithoutEditingTheOtherExposure() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectKind<SceneExposure> light = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        Effect<SceneExposure> first = new(Guid.NewGuid(), light, new SceneExposure(-2f));
        Effect<SceneExposure> picked = new(Guid.NewGuid(), light, new SceneExposure(0.125f));
        DarkroomState room = Studio.Room(doc) with { Stack = EffectChain.Validated([first, picked]).ThrowIfFail() };
        TestStrip strip = new(new StripSource.Strengths(picked.Id, Assert.Single(light.Main.ToSeq()).Key));
        float[] Values(TestStrip bands) => [.. bands.Bands(room).Select(band => {
            EffectChain chain = Assert.Single(band.Chain.ToSeq());
            Assert.Equal(first, chain.Effects[0]);
            float stops = Assert.IsType<Effect<SceneExposure>>(chain.Effects[1]).State.Stops;
            Assert.Equal(stops == 0.125f, band.Current);
            return stops;
        })];

        Assert.Equal([-0.875f, -0.375f, 0.125f, 0.625f, 1.125f], Values(strip));
        Assert.Equal([-0.375f, -0.125f, 0.125f, 0.375f, 0.625f], Values(strip with { StepZoom = -1 }));
    }

    [Fact]
    public async Task DraggingAPrintFilmBelowImageFormationIsRefusedWithoutMovingTheHiddenBase() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect light = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>()).First;
        Effect masked = light with { Id = Guid.NewGuid(), Where = Coverage.Highlights };
        Effect extra = light with { Id = Guid.NewGuid(), Where = Coverage.Shadows };
        Effect formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        Effect print = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain stack = EffectChain.Validated([masked, light, extra, formation, print]).ThrowIfFail();
        DarkroomState room = Studio.Room(doc) with { Stack = stack };
        Snapshot<DarkroomState> snapshot = await RhinoHost.RunAsync(use(Store.Open(StateSource.Held(room), new(CultureInfo.InvariantCulture)))
            .Bind(static store => store.Now).Bracket());
        Property<DarkroomState, Seq<Effect>> films = EffectRows.Films(snapshot).Member;

        Assert.Equal(Some(Seq(print, formation, extra, masked)), films.Read(room));
        Expect.FailedReason(films.Written(room, [formation, print, extra, masked]), ImagingReason.StageBorder);
        DarkroomState reordered = films.Written(room, [print, formation, masked, extra]).ThrowIfFail();
        Assert.Equal(Seq(extra, light, masked, formation, print), reordered.Stack.Effects);
    }

    [Fact]
    public async Task IsolatingOneFilmUsesItsObjectMaskEvenWhenAnotherCopyIsOpenOnAMaterial() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<Guid> doors = [Guid.NewGuid(), Guid.NewGuid()];
        Effect first = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>()).First with {
            Where = new CoverageSource.Objects(doors),
        };
        Effect last = first with { Id = Guid.NewGuid(), Where = new CoverageSource.Materials([Guid.NewGuid()]) };
        DarkroomView view = new() { Open = [first.Id, last.Id], Tool = Some<PictureTool>(new PictureTool.Part(first.Id, PartBy.Object)) };
        DarkroomState room = Studio.Room(doc) with { Stack = EffectChain.Validated([first, last]).ThrowIfFail(), View = view };
        SessionView session = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, DarkroomInterface.Picture, false);

        PictureKind.Isolated shown = Assert.IsType<PictureKind.Isolated>(room.Shown(session));

        Assert.Equal(doors, Assert.IsType<CoverageSource.Objects>(Assert.Single(shown.Mask.Layers).Source).Ids);
        Assert.True(shown.DimOutside);
        Assert.True(shown.Hatch.IsNone);
    }

    [Fact]
    public async Task CancellingTheFirstWarmthDragRemovesTheNewBaseAndLeavesTheLocalCorrectionAlone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect local = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<WhiteBalance>>()).First with { Where = Coverage.Shadows };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local)).ThrowIfFail();
        DarkroomState room = Studio.Room(doc) with { Stack = stack, View = new DarkroomView { Tool = Some<PictureTool>(new PictureTool.Light()) } };
        Temperature tungsten = new(3200d);

        (EffectChain dragged, EffectChain released) = await RhinoHost.RunAsync((
            from store in use(Store.Open(StateSource.Held(room), new(CultureInfo.InvariantCulture)))
            from before in store.Now
            let hand = LightPoint.Warmth.In(before)
            from started in hand.Write(EditPhase.Begin, tungsten)
            from moved in hand.Write(EditPhase.Preview, tungsten)
            from preview in store.Now
            from escape in hand.Write(EditPhase.Cancel, tungsten)
            from after in store.Now
            select (Assert.Single(preview.Targets).Stack, Assert.Single(after.Targets).Stack)).Bracket());

        Assert.Contains(local, dragged.Effects);
        Assert.Equal(tungsten, Assert.Single(dragged.Effects.OfType<Effect<WhiteBalance>>(), static film => film.Where == Coverage.Whole).State.White);
        Assert.Equal(stack.Effects, released.Effects);
    }

    public static TheoryData<float, float> BloomStrengths
        => new() {
            { 0f, Bloom.Default.Strength },
            { 0.23f, 0.23f },
        };

    [Theory]
    [MemberData(nameof(BloomStrengths))]
    public async Task GlowChangesTheMixAndRevivesOnlyAZeroStrength(float prior, float expected) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectKind<Bloom> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Bloom>>());
        Effect<Bloom> whole = new(Guid.NewGuid(), kind, Bloom.Default with { Strength = prior }) { Mix = 0f };
        Effect<Bloom> local = whole with { Id = Guid.NewGuid(), Where = Coverage.Shadows, Mix = 0.8f };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local), new EffectEdit.Insert(whole)).ThrowIfFail();

        DarkroomState changed = LightPoint.Glow.Written(Studio.Room(doc) with { Stack = stack }, Fraction.Half).ThrowIfFail();

        Assert.Equal(Seq(local, whole with { Mix = 0.5f, State = whole.State with { Strength = expected } }),
            toSeq(changed.Stack.Effects.OfType<Effect<Bloom>>()));
    }
}
