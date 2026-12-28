using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Grading;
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
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Controls.Forms;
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
        Snapshot<Workspace> snapshot = await RhinoHost.RunAsync(use(Rasm.Editing.Store.Open(StateSource.Held(room), new(CultureInfo.InvariantCulture)))
            .Bind(static store => store.Now).Bracket());
        Property<Workspace, Seq<Effect>> films = EffectRows.Films(snapshot, new Arrangement.List()).Member;

        Assert.Equal(Some(Seq(print, formation, extra, masked)), films.Read(room));
        Expect.FailedReason(films.Written(room, [formation, print, extra, masked]), ImagingReason.StageBorder);
        Assert.Equal(Seq(extra, light, masked, formation, print), films.Written(room, [print, formation, masked, extra]).ThrowIfFail().Stack.Effects);
    }

    [Fact]
    public async Task TheLightControlsGradeTheWholePictureAndLeaveLocalCorrectionsAsTheyWere() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect cooled = EffectSamples.Entry(WhiteBalance.Default) with { Where = Coverage.Shadows };
        Effect glowing = EffectSamples.Entry(GlareScene.Bloom) with { Where = Coverage.Shadows, Mix = 0.8f };
        Effect<GlareScene> dark = EffectSamples.Entry(GlareScene.Bloom with { Causes = [] }) with { Mix = 0f };
        EffectChain Graded(Effect<GlareScene> glow)
            => LightPoint.Warmth.Written(Studio.Room(doc) with { Stack = EffectChain.Validated([cooled, glowing, glow]).ThrowIfFail() }, new(3200d))
                .Bind(static warm => LightPoint.Glow.Written(warm, Fraction.Half)).ThrowIfFail().Stack;

        EffectChain revived = Graded(dark);
        Effect<GlareScene> faint = dark with { State = GlareScene.Veil };

        Assert.Equal(3200d, Assert.Single(revived.Effects.OfType<Effect<WhiteBalance>>(), static effect => effect.Where == Coverage.Whole).State.White.Cct);
        Assert.Equal(Seq(cooled, glowing), revived.Effects.Filter(static effect => effect.Where != Coverage.Whole));
        Assert.Contains(dark with { Mix = 0.5f, State = GlareScene.Bloom }, revived.Effects);
        Assert.Contains(faint with { Mix = 0.5f }, Graded(faint).Effects);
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
            => Assert.Equal(values.Map(value => Seq<Effect>(other, picked with { State = new SceneExposure(value) })), shown.Map(static band => Assert.Single(band.Chain.ToSeq()).Effects));
    }
}
