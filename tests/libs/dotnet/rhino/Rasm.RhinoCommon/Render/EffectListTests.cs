using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rhino;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class EffectListTests(Fixtures fixtures) {
    [Fact]
    public async Task RestoringACopiedStackRestoresTheHostSwitchesAndEffectOrder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from saved in use(() => doc.RenderSettings)
            from snapshot in use(saved.Duplicate)
            from original in use(() => snapshot.PostEffects)
            let before = original.Select(static row => (row.Id, row.Type, row.On, row.Shown)).ToArray()
            let target = before.First(static row => row.Type != PostEffectType.ToneMapping)
            from switched in EffectList.Edit(doc, new ListEdit.Switched(target.Id, !target.On, !target.Shown))
            from changed in use(() => doc.RenderSettings)
            from edited in use(() => changed.PostEffects)
            from found in use(() => edited.PostEffectDataFromId(target.Id))
            from observed in IO.lift(() => Assert.Equal((!target.On, !target.Shown), (found.On, found.Shown)))
            from copied in EffectList.Edit(doc, new ListEdit.CopiedFrom(snapshot))
            from restored in use(() => doc.RenderSettings)
            from effects in use(() => restored.PostEffects)
            from compared in IO.lift(() => Assert.Equal(before, effects.Select(static row => (row.Id, row.Type, row.On, row.Shown))))
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public async Task AnUnknownEffectAbortsTheWholeLiveStackEdit() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid id, bool on, bool shown) = await RhinoHost.RunAsync(IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            using PostEffectCollection effects = settings.PostEffects;
            using PostEffectData target = effects.First(static row => row.Type != PostEffectType.ToneMapping);
            return (target.Id, target.On, target.Shown);
        }).OnMainThread);
        await Expect.FailReasonAsync(EffectList.Edit(doc, new ListEdit.Switched(id, !on, !shown), new ListEdit.Switched(Guid.NewGuid(), true, true)).OnMainThread,
            RhinoReason.Missing);
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            using PostEffectCollection effects = settings.PostEffects;
            using PostEffectData target = effects.PostEffectDataFromId(id);
            Assert.Equal((on, shown), (target.On, target.Shown));
        }).OnMainThread);
    }
}
