using System.Globalization;
using CsCheck;
using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;
using Wacton.Unicolour;
using Xunit;

namespace Darkroom.Tests;

public sealed class PictureTests(Fixtures fixtures) {
    [Fact]
    public void EveryGalleryClickAddsAnIndependentFilmInStageOrderEvenWhenThatKindIsAlreadyPresent() {
        Seq<EffectKind> kinds = EffectCatalog.Standard.Kinds;
        Gen.Int[0, kinds.Count - 1].Array[1, 12].Sample(indices => {
            Seq<EffectKind> clicks = toSeq(indices.Append(indices[0])).Map(index => kinds[index]);
            EffectChain stack = clicks.Fold(EffectChain.Empty, static (prior, kind) => EffectRows.Inserted(prior, kind).ThrowIfFail());

            Assert.Equal(clicks.OrderBy(static kind => kind.Stage).Select(static kind => kind.Id), stack.Effects.Map(static film => film.Kind.Id));
            Assert.Distinct(stack.Effects.Map(static film => film.Id));
        });
    }

    [Fact]
    public async Task DraggingAPrintFilmBelowImageFormationIsRefusedWithoutMovingTheHiddenBase() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect light = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<SceneExposure>>()).First;
        Effect masked = light with { Id = Guid.NewGuid(), Where = Coverage.Highlights };
        Effect extra = light with { Id = Guid.NewGuid() };
        Effect formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        Effect print = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain stack = EffectChain.Validated([masked, light, extra, formation, print]).ThrowIfFail();
        DarkroomState room = new(doc, stack, None, LookLibrary.Empty, RenderQueue.Empty, new RunReading(None, false, None, new RenderFindings([])),
            DeliveryReading.Idle, new PictureReading(None), new DarkroomView());
        Snapshot<DarkroomState> snapshot = await RhinoHost.RunAsync(use(Store.Open(StateSource.Held(room), new(CultureInfo.InvariantCulture)))
            .Bind(static store => store.Now).Bracket());
        Property<DarkroomState, Seq<Effect>> films = EffectRows.Films(snapshot).Member;

        Assert.Equal(Some(Seq(print, formation, extra, masked)), films.Read(room));
        Expect.FailedReason(films.Written(room, [formation, print, extra, masked]), ImagingReason.StageBorder);
        DarkroomState reordered = films.Written(room, [print, formation, masked, extra]).ThrowIfFail();
        Assert.Equal(Seq(extra, masked), reordered.Stack.Effects.Filter(effect => effect.Id == extra.Id || effect.Id == masked.Id));
        Assert.Equal(light, Assert.Single(reordered.Stack.Effects, effect => effect.Id == light.Id));
    }

    [Fact]
    public void PointingTwiceCancelsOnlyThatObjectOrMaterialEvenWhenSeveralObjectsShareAFinish() {
        Guid[] objects = [Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid()];
        Guid[] finishes = [Guid.NewGuid(), Guid.NewGuid()];
        FrameSample[] pixels = [.. objects.Select((id, index) => new FrameSample(
            new Unicolour(ColourSpace.Rgb, 0.5, 0.5, 0.5), 0, None, Some(id), Some(finishes[index % finishes.Length])))];

        Gen.Int[0, pixels.Length - 1].Array[1, 30].Select(Gen.Bool).Sample((clicks, byObject) => {
            PartBy by = byObject ? PartBy.Object : PartBy.Material;
            Guid[] expected = [.. clicks.Select(index => byObject ? objects[index] : finishes[index % finishes.Length])
                .GroupBy(static id => id).Where(static group => int.IsOddInteger(group.Count())).Select(static group => group.Key).Order()];

            Coverage selection = clicks.Aggregate(Coverage.Whole, (mask, index) => PicturePart.Toggled(mask, by, pixels[index]));

            Assert.Equal(expected, selection.Layers switch {
                [] => Array.Empty<Guid>(),
                [{ Source: CoverageSource.Objects owners }] when byObject => owners.Ids.Order().ToArray(),
                [{ Source: CoverageSource.Materials owners }] when !byObject => owners.Ids.Order().ToArray(),
                _ => throw Xunit.Sdk.FailException.ForFailure($"Unexpected {by} selection {selection}"),
            });
        });
    }
}
