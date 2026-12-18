using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rhino;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class EffectListTests(Fixtures fixtures) {
    [Fact]
    public async Task AnEffectInASavedFrameRejectsEditsBeforeTryingToOpenTheFile() {
        FilePath path = FilePath.From(await fixtures.PathAsync("missing.rimage")).ThrowIfFail();
        Guid id = Guid.NewGuid();
        EffectListSource source = new EffectListSource.File(new FrameFile(path, new System.Drawing.Size(1, 1),
            [new EffectEntry(id, nameof(EffectEntry), PostEffectType.ToneMapping, On: true, Shown: true, Selected: false)]));
        ListEdit edit = new ListEdit.Selected(id);

        Fault<RhinoReason> refusal = await Expect.FailReasonAsync(EffectList.Edit(source, edit), RhinoReason.Unsupported);
        Assert.Equal((source, edit), refusal.Subject);
    }

    [Fact]
    public async Task RestoringACopiedStackRestoresTheHostSwitchesAndEffectOrder() {
        RhinoDoc doc = await DocumentWithEffectsAsync();
        await RhinoHost.RunAsync((
            from saved in use(() => doc.RenderSettings)
            from snapshot in use(saved.Duplicate)
            from original in use(() => snapshot.PostEffects)
            from rows in Scopes.Acquired(Calls.Many(() => original))
            let pair = rows.Where(static row => row.Type is not PostEffectType.ToneMapping)
                .GroupBy(static row => row.Type).First(static effects => effects.Skip(1).Any()).Take(2).ToArray()
            let first = pair[0].Id
            let second = pair[1].Id
            from modified in IO.lift(() => {
                pair[0].On = !pair[0].On;
                pair[0].Shown = !pair[0].Shown;
                Assert.True(original.MovePostEffectBefore(second, first));
            })
            from changed in Scopes.Acquired(Calls.Many(() => original))
            let expected = changed.Map(static row => (row.Id, row.Type, row.On, row.Shown)).Strict()
            from copied in EffectList.Edit(doc, new ListEdit.CopiedFrom(snapshot))
            from restored in use(() => doc.RenderSettings)
            from effects in use(() => restored.PostEffects)
            from live in Scopes.Acquired(Calls.Many(() => effects))
            from compared in IO.lift(() => Assert.Equal(expected, live.Map(static row => (row.Id, row.Type, row.On, row.Shown))))
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public async Task AnUnknownEffectAbortsTheWholeLiveStackEdit() {
        RhinoDoc doc = await DocumentWithEffectsAsync();
        (Guid id, bool on, bool shown) = await RhinoHost.RunAsync(IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            using PostEffectCollection effects = settings.PostEffects;
            using PostEffectData target = effects.First(static row => row.Type is not PostEffectType.ToneMapping);
            return (target.Id, target.On, target.Shown);
        }).OnMainThread);
        await Expect.FailReasonAsync(EffectList.Edit(doc, new ListEdit.Switched(id, !on, !shown), new ListEdit.Switched(Guid.NewGuid(), On: true, Shown: true)).OnMainThread,
            RhinoReason.Missing);
        await RhinoHost.RunAsync(IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            using PostEffectCollection effects = settings.PostEffects;
            using PostEffectData target = effects.PostEffectDataFromId(id);
            Assert.Equal((on, shown), (target.On, target.Shown));
        }).OnMainThread);
    }

    private async Task<RhinoDoc> DocumentWithEffectsAsync() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        return await RhinoHost.RunAsync(IO.lift(() => {
            using File3dm model = Assert.IsType<File3dm>(File3dm.Read(Path.Join(AppContext.BaseDirectory, "Render", "Effects.3dm")));
            using RenderSettings settings = model.Settings.RenderSettings;
            doc.RenderSettings = settings;
            return doc;
        }).OnMainThread);
    }
}
