using System.Globalization;
using System.Numerics;
using CsCheck;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Pictures;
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
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GradingTests(Fixtures fixtures) {
    [Fact]
    public async Task DraggingAPrintFilmBelowImageFormationIsRefusedWithoutMovingTheHiddenBase() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect light = EffectSamples.Entry(SceneExposure.Default);
        Effect masked = light with { Id = Guid.NewGuid(), Where = Coverage.Highlights };
        Effect extra = light with { Id = Guid.NewGuid(), Where = Coverage.Shadows };
        Effect formation = EffectSamples.Entry(ImageFormation.Default);
        Effect print = EffectSamples.Entry(Posterize.Default);
        Workspace room = Studio.Room(doc) with { Stack = EffectChain.Validated([masked, light, extra, formation, print]).ThrowIfFail() };
        Snapshot<Workspace> snapshot = await RhinoHost.RunAsync(use(StateSource.Held(room).Open(new(CultureInfo.InvariantCulture)))
            .Bind(static store => store.Now).Bracket());
        Property<Workspace, Seq<Effect>> films = EffectRows.List(snapshot).Member;

        Assert.Equal(Some(Seq(print, formation, extra, masked)), films.Read(room));
        Expect.FailedReason(films.Written(room, [formation, print, extra, masked]), ImagingReason.StageBorder);
        Assert.Equal(Seq(extra, light, masked, formation, print), films.Written(room, [print, formation, masked, extra]).ThrowIfFail().Stack.Effects);
    }

    [Fact]
    public async Task CancellingTheFirstWarmthDragRemovesTheNewBaseAndLeavesTheLocalCorrectionAlone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect local = EffectSamples.Entry(WhiteBalance.Default) with { Where = Coverage.Shadows };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local)).ThrowIfFail();
        Workspace room = Studio.Room(doc) with { Stack = stack, View = new WorkspaceView { Tool = Some<PictureTool>(new PictureTool.Light()) } };

        (EffectChain dragged, EffectChain released) = await RhinoHost.RunAsync((
            from store in use(StateSource.Held(room).Open(new(CultureInfo.InvariantCulture)))
            from before in store.Now
            let hand = BaseAdjustments.Warmth.In(before)
            from started in hand.Write(EditPhase.Begin, new(3200d))
            from moved in hand.Write(EditPhase.Preview, new(3200d))
            from preview in store.Now
            from escaped in hand.Write(EditPhase.Cancel, new(3200d))
            from after in store.Now
            select (Assert.Single(preview.Targets).Stack, Assert.Single(after.Targets).Stack)).Bracket().OnMainThread);

        Assert.Contains(local, dragged.Effects);
        Assert.Equal(3200d, Assert.Single(dragged.Effects.OfType<Effect<WhiteBalance>>(), static effect => effect.Where == Coverage.Whole).State.White.Cct);
        Assert.Equal(stack.Effects, released.Effects);
    }

    [Theory]
    [InlineData(0f, true)]
    [InlineData(0.23f, false)]
    public async Task GlowChangesTheMixAndRevivesOnlyAZeroStrength(float share, bool revived) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect<GlareScene> whole = EffectSamples.Entry(GlareScene.Bloom with { Causes = [new GlareCause { Kind = new GlareHalo { Share = new Vector3(share) } }] }) with { Mix = 0f };
        Effect<GlareScene> local = whole with { Id = Guid.NewGuid(), Where = Coverage.Shadows, Mix = 0.8f };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local), new EffectEdit.Insert(whole)).ThrowIfFail();

        Workspace changed = BaseAdjustments.Glow.Written(Studio.Room(doc) with { Stack = stack }, Fraction.Half).ThrowIfFail();

        Assert.Equal(Seq(local, whole with { Mix = 0.5f, State = revived ? GlareScene.Bloom : whole.State }), toSeq(changed.Stack.Effects.OfType<Effect<GlareScene>>()));
    }

    [Fact]
    public async Task EditingOneFilmByIdReplacesItInPlacePassesTheEditsRefusalAndRefusesAnIdTheStackLacks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect first = EffectSamples.Entry(new SceneExposure(-1.5f));
        Effect second = EffectSamples.Entry(new SceneExposure(0.75f));
        Workspace room = Studio.Room(doc) with { Stack = EffectChain.Validated([first, second]).ThrowIfFail() };

        Workspace edited = room.Edited(second.Id, static effect => effect with { Mix = 0.25f }).ThrowIfFail();

        Assert.Equal(Seq(first, second with { Mix = 0.25f }), edited.Stack.Effects);
        Expect.FailedReason(room.Edited(second.Id, static effect => Fault.Of(FinishingReason.LookChannels, effect.Id)), FinishingReason.LookChannels);
        Expect.FailedReason(room.Edited(Guid.NewGuid(), static effect => effect), FinishingReason.Missing);
    }

    [Fact]
    public void HoveringPreviewsTheSameIndependentCopyThatClickingInserts() {
        EffectKind light = EffectSamples.Entry(SceneExposure.Default).Kind;
        EffectKind print = EffectSamples.Entry(Posterize.Default).Kind;
        Effect formation = EffectSamples.Entry(ImageFormation.Default);
        EffectChain preview = EffectChain.Validated([formation]).ThrowIfFail().TryInsert(light.First).ThrowIfFail().Stack;
        Assert.Equal(SceneExposure.Default, Assert.Single(preview.Effects.OfType<Effect<SceneExposure>>()).State);

        Gen.Bool.Array[1, 16].Sample(choices => {
            Effect<SceneExposure> held = EffectSamples.Entry(new SceneExposure(-2f));
            Seq<bool> clicks = [.. choices, true, false, false];
            EffectChain clicked = clicks.Fold(EffectChain.Validated([held, formation]).ThrowIfFail(), (stack, scene) =>
                stack.Applied(stack.TryInsert((scene ? light : print).First).ThrowIfFail().Edit).ThrowIfFail());
            (EffectEdit.Insert click, EffectChain hovered) = clicked.TryInsert(light.First).ThrowIfFail();
            Assert.Equal(clicked.Applied(click).ThrowIfFail().Effects, hovered.Effects);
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
        Effect<Defocus> preview = Assert.Single(EffectChain.Empty.TryInsert(blur.First).ThrowIfFail().Stack.Effects.OfType<Effect<Defocus>>());
        Property<Effect, ShortSideLength> radius = Effect.Setting(static (Defocus state) => state.Radius.Value);

        Assert.Equal(Defocus.Default.Radius.Value, preview.State.Radius.Value);
        Assert.True(radius.Domain(preview).Admitted(preview.State.Radius.Value).IsSucc);
    }

    [Fact]
    public async Task FinerHalvesTheSpacingOfTheFiveBandsWithoutEditingTheOtherExposure() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect<SceneExposure> other = EffectSamples.Entry(new SceneExposure(-2f));
        Effect<SceneExposure> picked = EffectSamples.Entry(new SceneExposure(0.125f));
        Workspace room = Studio.Room(doc) with { Stack = EffectChain.Validated([other, picked]).ThrowIfFail() };
        Property<Effect, float> stops = Effect.Setting(static (SceneExposure state) => state.Stops);
        TestStrip strip = new(new StripSource.Strengths(picked.Id, stops.Key));
        TestStrip finer = strip.Zoom(Assert.IsType<Domain<float>.Measured>(stops.Domain(picked)).Scale, -1).ThrowIfFail();

        Seq<Seq<TestBand>> bands = await RhinoHost.RunAsync(IO.lift(() => Seq(strip, finer).Map(shown => shown.Bands(room).Strict()).Strict()).OnMainThread);

        Exposed(bands[0], -0.875f, -0.375f, 0.125f, 0.625f, 1.125f);
        Exposed(bands[1], -0.375f, -0.125f, 0.125f, 0.375f, 0.625f);

        void Exposed(Seq<TestBand> shown, params Seq<float> values)
            => Assert.Equal(values.Map(value => (value == picked.State.Stops, Seq<Effect>(other, picked with { State = new SceneExposure(value) }))),
                shown.Map(static band => (band.Current, Assert.Single(band.Chain.ToSeq()).Effects)));
    }
}
