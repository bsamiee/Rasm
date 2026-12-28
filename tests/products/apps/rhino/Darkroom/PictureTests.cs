using System.Globalization;
using System.Numerics;
using CsCheck;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Pictures;
using Darkroom.Queue.Planning;
using Rasm.Drafting.Sheets;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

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
                Vector2 reach = Vector2.Max((high - low) * new Vector2(across, down), new Vector2(2f / width, 2f / height));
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
        System.Drawing.Size view = new(1024, 1024);
        UnitRect prior = new(UnitPoint.Start, UnitPoint.BottomTrailing);
        UnitRect free = new(UnitPoint.Start, new UnitPoint(Fraction.Half, Fraction.Clamped(0.75f)));
        Fraction pixel = Fraction.Clamped(1f / view.Width);
        Fraction half = Fraction.Clamped(0.5f / view.Width);
        UnitRect smallest = new(prior.Low, new UnitPoint(pixel, pixel));

        Assert.Equal(free, new FrameRatio.Whole().Resized(prior, free, view));
        Assert.Equal(smallest, FrameRatio.Square.Resized(prior, smallest, view));
        Assert.Equal(prior, FrameRatio.SixteenNine.Resized(prior, new UnitRect(prior.Low, new UnitPoint(half, Fraction.Half)), view));
        Assert.Equal(prior, FrameRatio.SixteenNine.Resized(prior, new UnitRect(prior.Low, new UnitPoint(Fraction.Half, half)), view));
    }

    [Fact]
    public async Task EditingOneFilmByIdReplacesItInPlacePassesTheEditsRefusalAndRefusesAnIdTheStackLacks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect first = EffectSamples.Entry(new SceneExposure(-1.5f));
        Effect second = EffectSamples.Entry(new SceneExposure(0.75f));
        Workspace workspace = Studio.Room(doc) with { Stack = EffectChain.Validated([first, second]).ThrowIfFail() };

        Workspace edited = workspace.Edited(second.Id, static film => film with { Mix = 0.25f }).ThrowIfFail();

        Assert.Equal(Seq(first, second with { Mix = 0.25f }), edited.Stack.Effects);
        Expect.FailedReason(workspace.Edited(second.Id, static film => Fault.Of(FinishingReason.LookChannels, film.Id)), FinishingReason.LookChannels);
        Expect.FailedReason(workspace.Edited(Guid.NewGuid(), static film => film), FinishingReason.Missing);
    }

    [Fact]
    public void PaperFramesUseTheRegionsSheetsAndRoundOnlyAfterRotatingAtTheRequestedResolution() {
        Seq<FrameRatio.Paper> metric = FrameRatio.Regional(new RegionInfo("DE"));
        Seq<FrameRatio.Paper> imperial = FrameRatio.Regional(new RegionInfo("US"), 144d);
        FrameRatio.Paper a2 = Assert.Single(metric, static paper => paper.Size.Equals(SheetSize.Standard.A2)) with { Orientation = SheetOrientation.Landscape };
        FrameRatio.Paper arch = Assert.Single(imperial, static paper => paper.Size.Equals(SheetSize.Standard.ArchD)) with { Orientation = SheetOrientation.Portrait };
        UnitRect frame = Assert.Single(a2.Area(new System.Drawing.Size(1024, 768)).ToSeq());
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Region = new RenderRegion.Share(frame) };

        Assert.DoesNotContain(metric, static paper => paper.Size.Equals(SheetSize.Standard.ArchD));
        Assert.DoesNotContain(imperial, static paper => paper.Size.Equals(SheetSize.Standard.A2));
        Assert.Equal((7016, 4961), (a2.Pixels.Width, a2.Pixels.Height));
        Assert.Equal((24 * 144, 36 * 144), (arch.Pixels.Width, arch.Pixels.Height));
        Assert.Equal(RegionOutput.Window, Assert.IsType<RenderStart.Region>(view.Job.Start).Output);
        Assert.Equal(RegionOutput.Enlarged, Assert.IsType<RenderStart.Region>((view with { Size = a2.RenderSize }).Job.Start).Output);
    }

    [Fact]
    public void HoveringPreviewsTheSameIndependentCopyThatClickingInserts() {
        EffectKind light = EffectSamples.Entry(SceneExposure.Default).Kind;
        EffectKind print = EffectSamples.Entry(Posterize.Default).Kind;
        Effect formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        EffectChain start = EffectChain.Validated([formation]).ThrowIfFail();
        EffectChain preview = EffectGallery.Tried(start, light).ThrowIfFail().Stack;
        Assert.Equal(SceneExposure.Default, Assert.Single(preview.Effects.OfType<Effect<SceneExposure>>()).State);

        Gen.Bool.Array[1, 16].Sample(choices => {
            Effect<SceneExposure> held = EffectSamples.Entry(new SceneExposure(-2f));
            EffectChain edited = EffectChain.Validated([held, formation]).ThrowIfFail();
            Seq<bool> clicks = [.. choices, true, false, false];
            EffectChain clicked = clicks.Fold(edited, (stack, scene) =>
                EffectGallery.Inserted(stack, scene ? light : print).ThrowIfFail());
            EffectChain hovered = EffectGallery.Tried(clicked, light).ThrowIfFail().Stack;
            Assert.Equal(EffectGallery.Inserted(clicked, light).ThrowIfFail().Effects, hovered.Effects);
            Assert.Equal(clicked.Effects, hovered.Effects.Filter(effect => clicked.Find(effect.Id).IsSome));
            Assert.Equal(held, clicked.Effects[0]);
            Assert.Distinct(clicked.Effects.Map(static effect => effect.Id));
            int scenes = 1 + clicks.Count(static scene => scene);
            Seq<EffectKind> order = [.. Enumerable.Repeat(light, scenes), formation.Kind, .. Enumerable.Repeat(print, clicks.Count + 1 - scenes)];
            Assert.Equal(order, clicked.Effects.Map(static effect => effect.Kind));
            Assert.Equal(formation, clicked.Effects[scenes]);
        });
    }

    [Fact]
    public void HoveringDefocusPreviewsItsDeclaredAperture() {
        EffectKind blur = EffectSamples.Entry(Defocus.Default).Kind;
        Effect<Defocus> preview = Assert.Single(EffectGallery.Tried(EffectChain.Empty, blur).ThrowIfFail().Stack.Effects.OfType<Effect<Defocus>>());
        Property<Effect, ShortSideLength> radius = Effect.Setting(static (Defocus state) => state.Radius.Value);

        Assert.Equal(Defocus.Default.Radius.Value, preview.State.Radius.Value);
        Assert.True(radius.Domain(preview).Admitted(preview.State.Radius.Value).IsSucc);
    }

    [Fact]
    public async Task FinerHalvesTheSpacingOfTheFiveBandsWithoutEditingTheOtherExposure() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect<SceneExposure> first = EffectSamples.Entry(new SceneExposure(-2f));
        Effect<SceneExposure> picked = EffectSamples.Entry(new SceneExposure(0.125f));
        Workspace workspace = Studio.Room(doc) with { Stack = EffectChain.Validated([first, picked]).ThrowIfFail() };
        Property<Effect, float> stops = Effect.Setting(static (SceneExposure state) => state.Stops);
        TestStrip strip = new(new StripSource.Strengths(picked.Id, stops.Key));
        TestStrip finer = strip.Zoom(Assert.IsType<Domain<float>.Measured>(stops.Domain(picked)).Scale, -1).ThrowIfFail();

        Seq<(TestStrip Strip, float[] Stops)> cases = [
            (strip, [-0.875f, -0.375f, 0.125f, 0.625f, 1.125f]),
            (finer, [-0.375f, -0.125f, 0.125f, 0.375f, 0.625f]),
        ];
        Seq<Seq<TestBand>> bands = await RhinoHost.RunAsync(IO.lift(() => cases.Map(row => row.Strip.Bands(workspace).Strict()).Strict()).OnMainThread);

        Assert.All(bands, (shown, index) => Assert.Equal(
            cases[index].Stops.Select(value => (Current: value == picked.State.Stops, Effects: Seq<Effect>(first, picked with { State = new SceneExposure(value) }))),
            shown.Select(static band => (band.Current, Assert.Single(band.Chain.ToSeq()).Effects))));
    }

    [Fact]
    public async Task DraggingAPrintFilmBelowImageFormationIsRefusedWithoutMovingTheHiddenBase() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect light = EffectSamples.Entry(SceneExposure.Default);
        Effect masked = light with { Id = Guid.NewGuid(), Where = Coverage.Highlights };
        Effect extra = light with { Id = Guid.NewGuid(), Where = Coverage.Shadows };
        Effect formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        Effect print = EffectSamples.Entry(Posterize.Default);
        EffectChain stack = EffectChain.Validated([masked, light, extra, formation, print]).ThrowIfFail();
        Workspace workspace = Studio.Room(doc) with { Stack = stack };
        Snapshot<Workspace> snapshot = await RhinoHost.RunAsync(use(Rasm.Editing.Store.Open(StateSource.Held(workspace), new(CultureInfo.InvariantCulture)))
            .Bind(static store => store.Now).Bracket());
        Property<Workspace, Seq<Effect>> films = EffectRows.Films(snapshot, new Arrangement.List()).Member;

        Assert.Equal(Some(Seq(print, formation, extra, masked)), films.Read(workspace));
        Expect.FailedReason(films.Written(workspace, [formation, print, extra, masked]), ImagingReason.StageBorder);
        Workspace reordered = films.Written(workspace, [print, formation, masked, extra]).ThrowIfFail();
        Assert.Equal(Seq(extra, light, masked, formation, print), reordered.Stack.Effects);
    }

    [Fact]
    public async Task IsolatingOneFilmUsesItsObjectMaskEvenWhenAnotherCopyIsOpenOnAMaterial() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<Guid> doors = [Guid.NewGuid(), Guid.NewGuid()];
        Effect first = EffectSamples.Entry(SceneExposure.Default) with { Where = new CoverageSource.Objects(doors) };
        Effect last = first with { Id = Guid.NewGuid(), Where = new CoverageSource.Materials([Guid.NewGuid()]) };
        WorkspaceView view = new() { Open = [first.Id, last.Id], Tool = Some<PictureTool>(new PictureTool.Part(first.Id, PartBy.Object)) };
        Workspace workspace = Studio.Room(doc) with { Stack = EffectChain.Validated([first, last]).ThrowIfFail(), View = view };
        SessionView session = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false);

        PictureKind.Isolated shown = Assert.IsType<PictureKind.Isolated>(workspace.Shown(session));

        Assert.Equal(doors, Assert.IsType<CoverageSource.Objects>(Assert.Single(shown.Mask.Layers).Source).Ids);
        Assert.True(shown.DimOutside);
        Assert.True(shown.Hatch.IsNone);
    }

    [Fact]
    public async Task CancellingTheFirstWarmthDragRemovesTheNewBaseAndLeavesTheLocalCorrectionAlone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect local = EffectSamples.Entry(WhiteBalance.Default) with { Where = Coverage.Shadows };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local)).ThrowIfFail();
        Workspace workspace = Studio.Room(doc) with { Stack = stack, View = new WorkspaceView { Tool = Some<PictureTool>(new PictureTool.Light()) } };

        (EffectChain dragged, EffectChain released) = await RhinoHost.RunAsync((
            from store in use(Rasm.Editing.Store.Open(StateSource.Held(workspace), new(CultureInfo.InvariantCulture)))
            from before in store.Now
            let hand = LightPoint.Warmth.In(before)
            from started in hand.Write(EditPhase.Begin, new(3200d))
            from moved in hand.Write(EditPhase.Preview, new(3200d))
            from preview in store.Now
            from escape in hand.Write(EditPhase.Cancel, new(3200d))
            from after in store.Now
            select (Assert.Single(preview.Targets).Stack, Assert.Single(after.Targets).Stack)).Bracket().OnMainThread);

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
        Effect<Bloom> whole = EffectSamples.Entry(Bloom.Default with { Strength = prior }) with { Mix = 0f };
        Effect<Bloom> local = whole with { Id = Guid.NewGuid(), Where = Coverage.Shadows, Mix = 0.8f };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local), new EffectEdit.Insert(whole)).ThrowIfFail();

        Workspace changed = LightPoint.Glow.Written(Studio.Room(doc) with { Stack = stack }, Fraction.Half).ThrowIfFail();

        Assert.Equal(Seq(local, whole with { Mix = 0.5f, State = whole.State with { Strength = expected } }),
            toSeq(changed.Stack.Effects.OfType<Effect<Bloom>>()));
    }
}
