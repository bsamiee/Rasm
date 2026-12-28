using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Files;
using Rhino;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.PostEffects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectListTests(Fixtures fixtures) {
    [Fact]
    public async Task AnEffectInASavedFrameRejectsEditsBeforeTryingToOpenTheFile() {
        FilePath path = FilePath.From(await fixtures.PathAsync("missing.rimage")).ThrowIfFail();
        Guid id = Guid.NewGuid();
        using FrameFile file = new(path, new System.Drawing.Size(1, 1), [new EffectEntry(id, nameof(EffectEntry), PostEffectType.ToneMapping, On: true, Shown: true, Selected: false)]);
        EffectListSource source = file;
        ListEdit edit = new ListEdit.Selected(id);

        Fault<RhinoReason> refusal = await Expect.FailReasonAsync(EffectList.Edit(source, edit), RhinoReason.Unsupported);
        Assert.Equal((source, edit), refusal.Subject);
    }

    [Fact]
    public async Task RestoringACopiedStackRestoresTheHostSwitchesAndEffectOrder() {
        RhinoDoc doc = await DocumentWithEffectsAsync();
        (Seq<EffectEntry> held, (EffectEntry First, EffectEntry Second) pair, Seq<EffectEntry> copied) = await RhinoHost.RunAsync((
            from held in EffectList.Read(doc)
            let pair = held.Zip(held.Tail).First(static pair => pair.First.Stage == pair.Second.Stage && pair.First.Stage is not PostEffectType.ToneMapping)
            from settings in use(() => doc.RenderSettings)
            from other in use(settings.Duplicate)
            from effects in use(() => other.PostEffects)
            from first in use(() => effects.PostEffectDataFromId(pair.First.Id))
            from modified in IO.lift(() => {
                (first.On, first.Shown) = (!pair.First.On, !pair.First.Shown);
                Assert.True(effects.MovePostEffectBefore(pair.Second.Id, pair.First.Id));
            })
            from edited in EffectList.Edit(doc, new ListEdit.CopiedFrom(other))
            from copied in EffectList.Read(doc)
            select (held, pair, copied)).Bracket().OnMainThread);

        Assert.Equal(held.Map(row => row == pair.First ? pair.Second : row == pair.Second ? pair.First with { On = !pair.First.On, Shown = !pair.First.Shown } : row), copied);
    }

    [Fact]
    public async Task AnUnknownEffectAbortsTheWholeLiveStackEdit() {
        RhinoDoc doc = await DocumentWithEffectsAsync();
        Seq<EffectEntry> held = await RhinoHost.RunAsync(EffectList.Read(doc));
        EffectEntry known = held.First(static row => row.Stage is not PostEffectType.ToneMapping);

        _ = await Expect.FailReasonAsync(
            EffectList.Edit(doc, new ListEdit.Switched(known.Id, !known.On, !known.Shown), new ListEdit.Switched(Guid.NewGuid(), On: true, Shown: true)).OnMainThread, RhinoReason.Missing);
        Assert.Equal(held, await RhinoHost.RunAsync(EffectList.Read(doc)));
    }

    private async Task<RhinoDoc> DocumentWithEffectsAsync() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        return await RhinoHost.RunAsync(IO.lift(() => {
            using File3dm model = Assert.IsType<File3dm>(File3dm.Read(Path.Join(AppContext.BaseDirectory, "Render", "PostEffects", "Effects.3dm")));
            using RenderSettings settings = model.Settings.RenderSettings;
            doc.RenderSettings = settings;
            return doc;
        }).OnMainThread);
    }
}
