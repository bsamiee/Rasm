using System.Text.Json;
using Darkroom.Grading;
using Darkroom.Looks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class LookTests(Fixtures fixtures) {
    private static readonly Effect s_poster = EffectSamples.Entry(Posterize.Default);

    [Fact]
    public void ApplyingAnotherMonitorsLookCannotChangeTheCurrentDisplayTransform() {
        Effect<ImageFormation> formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        EffectChain Shown(DisplayDevice device, params Seq<Effect> films)
            => EffectChain.Validated([formation with { State = formation.State with { Device = Some(device) } }, .. films]).ThrowIfFail();
        Look.Stack there = new(Guid.NewGuid(), "Print", RenderSettingsSource.Stored, Shown(DisplayDevice.Srgb, s_poster));

        Assert.Equal(Shown(DisplayDevice.DisplayP3, s_poster).Effects, there.On(Shown(DisplayDevice.DisplayP3)).ThrowIfFail().Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OneUndoTakesBackALooksGradeWithItsChoiceAndRhinosOwnEffectsStayAsTheyWere() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack dawn = new(Guid.NewGuid(), "Dawn", RenderSettingsSource.Stored, EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(s_poster)).ThrowIfFail());
        Look.Stack evening = new(Guid.NewGuid(), "Evening", RenderSettingsSource.Stored,
            dawn.Effects.Applied(new EffectEdit.Insert(EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f }))).ThrowIfFail());

        (Seq<EffectEntry> before, Seq<EffectEntry> after, int added, string latest, DocumentGrade undone, DocumentGrade redone) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from opening in EffectList.Read(doc)
            from first in LookLibrary.Apply(doc, dawn)
            let held = doc.GetUndoRecords().Length
            from next in LookLibrary.Apply(doc, evening)
            let records = doc.GetUndoRecords()
            from closing in EffectList.Read(doc)
            from back in UndoRecords.Move(doc, -1)
            from prior in DocumentGrade.Read(doc)
            from forth in UndoRecords.Move(doc, 1)
            from restored in DocumentGrade.Read(doc)
            select (opening, closing, records.Length - held, records[0].Description, prior, restored)).OnMainThread);

        Assert.Equal((1, $"Look {evening.Name}"), (added, latest));
        Assert.Equal((Some(dawn.Id), dawn.Effects.Effects), (undone.ActiveLook, undone.Stack.Effects));
        Assert.Equal((Some(evening.Id), evening.Effects.Effects), (redone.ActiveLook, redone.Stack.Effects));
        Assert.Single(after, static entry => entry.Id == typeof(GradeEffect).GUID);
        Assert.Equal(before.Filter(static entry => entry.Id != typeof(GradeEffect).GUID), after.Filter(static entry => entry.Id != typeof(GradeEffect).GUID));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TwoFilmsSharingAMissingTableWarnOnceAndTheIndependentFilmStillApplies() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string absent = await fixtures.PathAsync("Absent.cube");
        Effect tint = EffectSamples.Entry(ColorLut.Default with { Lut = Some(absent) }, EffectStage.SceneLight);
        Effect second = tint with { Id = Guid.NewGuid() };
        Look.Stack look = new(Guid.NewGuid(), "Outside", RenderSettingsSource.Stored, EffectChain.Validated([tint, second, s_poster]).ThrowIfFail());

        (string history, DocumentGrade grade) = await RhinoHost.RunAsync((
            from offset in IO.lift(static () => RhinoApp.CommandHistoryWindowText.Length)
            from applied in LookLibrary.Apply(doc, look)
            from stored in DocumentGrade.Read(doc)
            select (RhinoApp.CommandHistoryWindowText[offset..], stored)).OnMainThread);

        Assert.Single(history.Split('\n'), line => line.Contains(Path.GetFileName(absent), StringComparison.Ordinal));
        Assert.Equal(Seq(tint with { On = false }, second with { On = false }, s_poster), grade.Stack.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ADropWithAFileNobodyReadsNamesItAndTheLookFileAloneJoinsTheDocumentsLooks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.From(await fixtures.PathAsync("Sunroom.json")).ThrowIfFail();
        FilePath foreign = file.With(FileExtension.Create(".3dm"));
        EffectChain stack = EffectChain.Validated([s_poster with { Mix = 0.375f }]).ThrowIfFail();
        await File.WriteAllBytesAsync(file.To(), JsonSerializer.SerializeToUtf8Bytes(stack, EffectCatalog.Standard.Info), TestContext.Current.CancellationToken);
        Workspace room = Studio.Room(doc);

        Assert.Equal(foreign, Expect.FailedReason(room.Taking([file, foreign]), Rasm.Skia.SkiaReason.Unfit).Subject);
        LookLibrary library = await RhinoHost.RunAsync((IO.lift(room.Taking([file])).Flatten() >> LookLibrary.Read(doc)).OnMainThread);

        Look.Stack loaded = Assert.Single(library.Stacks, static look => look.Location == Some<PresetLocation>(RenderSettingsSource.Stored));
        Assert.Equal(("Sunroom", stack.Effects), (loaded.Name, loaded.Effects.Effects));
    }
}
