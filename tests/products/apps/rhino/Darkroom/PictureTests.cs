using System.Globalization;
using System.Numerics;
using CsCheck;
using Darkroom.Interface;
using Rasm.Drafting;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using SkiaSharp;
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
    public void ResizingALockedFrameKeepsItsProportionTheCornerOppositeTheDragAndFillsTheDraggedBox()
        => Gen.Int[16, 4096].Select(Gen.Int[16, 4096], Gen.Int[1, 8], Gen.Int[1, 8], Gen.Float[0.1f, 1f], Gen.Float[0.1f, 1f], Gen.Bool)
            .Sample(static (width, height, wide, tall, across, down, fromLow) => {
                System.Drawing.Size view = new(width, height);
                FrameRatio ratio = new FrameRatio.Proportion(wide, tall);
                UnitRect prior = Assert.Single(ratio.Area(view).ToSeq());
                Vector2 low = prior.Low.Vector;
                Vector2 high = prior.High.Vector;
                Vector2 reach = (high - low) * new Vector2(across, down);
                UnitRect moved = fromLow
                    ? new UnitRect(prior.Low, new UnitPoint(Fraction.Clamped(low.X + reach.X), Fraction.Clamped(low.Y + reach.Y)))
                    : new UnitRect(new UnitPoint(Fraction.Clamped(high.X - reach.X), Fraction.Clamped(high.Y - reach.Y)), prior.High);

                UnitRect resized = ratio.Resized(prior, moved, view);
                Vector2 size = resized.High.Vector - resized.Low.Vector;

                Assert.Equal(fromLow ? prior.Low : prior.High, fromLow ? resized.Low : resized.High);
                Assert.Equal((double)wide / tall, (double)size.X * width / ((double)size.Y * height), 1e-3 * wide / tall);
                Assert.True(size.X <= reach.X + 1e-5f && size.Y <= reach.Y + 1e-5f, string.Create(CultureInfo.InvariantCulture, $"{size} exceeds the dragged box {reach}"));
                Assert.True(float.Abs(size.X - reach.X) < 1e-5f || float.Abs(size.Y - reach.Y) < 1e-5f,
                    string.Create(CultureInfo.InvariantCulture, $"{size} leaves the dragged box {reach} unfilled"));
            });

    [Fact]
    public void AWholeFrameFollowsTheDragWhileADragBelowOnePixelKeepsThePriorFrame() {
        System.Drawing.Size view = new(1600, 900);
        UnitRect prior = new(new UnitPoint(Fraction.Clamped(0.1f), Fraction.Clamped(0.2f)), new UnitPoint(Fraction.Clamped(0.7f), Fraction.Clamped(0.9f)));
        UnitRect free = new(prior.Low, new UnitPoint(Fraction.Clamped(0.4f), Fraction.Clamped(0.85f)));
        UnitRect sliver = new(prior.Low, new UnitPoint(Fraction.Clamped(0.1003f), Fraction.Clamped(0.6f)));

        Assert.Equal(free, new FrameRatio.Whole().Resized(prior, free, view));
        Assert.Equal(prior, FrameRatio.SixteenNine.Resized(prior, sliver, view));
    }

    [Fact]
    public async Task EditingOneFilmByIdReplacesItInPlacePassesTheEditsRefusalAndRefusesAnIdTheStackLacks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectKind<SceneExposure> light = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>());
        Effect first = new Effect<SceneExposure>(Guid.NewGuid(), light, new SceneExposure(-1.5f));
        Effect second = new Effect<SceneExposure>(Guid.NewGuid(), light, new SceneExposure(0.75f));
        DarkroomState room = Studio.Room(doc) with { Stack = EffectChain.Validated([first, second]).ThrowIfFail() };

        DarkroomState edited = room.Edited(second.Id, static film => film with { Mix = 0.25f }).ThrowIfFail();

        Assert.Equal(Seq(first, second with { Mix = 0.25f }), edited.Stack.Effects);
        Expect.FailedReason(room.Edited(second.Id, static film => Fault.Of(DarkroomReason.Included, film.Id)), DarkroomReason.Included);
        Expect.FailedReason(room.Edited(Guid.NewGuid(), static film => film), DarkroomReason.Missing);
    }

    [Fact]
    public void PaperFramesUseTheRegionsSheetsAndRoundOnlyAfterRotatingAtTheRequestedResolution() {
        Seq<FrameRatio.Paper> metric = FrameRatio.Regional(new RegionInfo("DE"));
        Seq<FrameRatio.Paper> imperial = FrameRatio.Regional(new RegionInfo("US"), 144d);
        FrameRatio.Paper a2 = Assert.Single(metric, static paper => paper.Size.Equals(SheetSize.Standard.A2)) with { Orientation = SheetOrientation.Landscape };
        FrameRatio.Paper arch = Assert.Single(imperial, static paper => paper.Size.Equals(SheetSize.Standard.ArchD)) with { Orientation = SheetOrientation.Portrait };

        Assert.DoesNotContain(metric, static paper => paper.Size.Equals(SheetSize.Standard.ArchD));
        Assert.DoesNotContain(imperial, static paper => paper.Size.Equals(SheetSize.Standard.A2));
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
            Seq<bool> clicks = [.. choices, true, false, false];
            EffectChain clicked = clicks.Fold(edited, (stack, scene) =>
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
        float[] Values(TestStrip bands)
            => [.. bands.Bands(room).Select(band => {
            EffectChain chain = Assert.Single(band.Chain.ToSeq());
            Assert.Equal(first, chain.Effects[0]);
            float stops = Assert.IsType<Effect<SceneExposure>>(chain.Effects[1]).State.Stops;
            Assert.Equal(stops is 0.125f, band.Current);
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
        Property<DarkroomState, Seq<Effect>> films = EffectRows.Films(snapshot, new Arrangement.List()).Member;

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
        SessionView session = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, DarkroomInterface.Picture, Hidden: false);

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

        (EffectChain dragged, EffectChain released) = await RhinoHost.RunAsync((
            from store in use(Store.Open(StateSource.Held(room), new(CultureInfo.InvariantCulture)))
            from before in store.Now
            let hand = LightPoint.Warmth.In(before)
            from started in hand.Write(EditPhase.Begin, new(3200d))
            from moved in hand.Write(EditPhase.Preview, new(3200d))
            from preview in store.Now
            from escape in hand.Write(EditPhase.Cancel, new(3200d))
            from after in store.Now
            select (Assert.Single(preview.Targets).Stack, Assert.Single(after.Targets).Stack)).Bracket());

        Assert.Contains(local, dragged.Effects);
        Assert.Equal(3200d, Assert.Single(dragged.Effects.OfType<Effect<WhiteBalance>>(), static film => film.Where == Coverage.Whole).State.White.Cct);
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
