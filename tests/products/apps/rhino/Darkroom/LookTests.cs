using System.Text.Json;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Looks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class LookTests(Fixtures fixtures) {
    private static readonly Effect s_poster = EffectSamples.Entry(Posterize.Default);

    // --- [PLACES]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task MovingALookHonorsTheDestinationNamespaceEvenWhenStudioAndPersonalLooksAreBothVisible() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        PresetLocation studio = new PresetLocation.Shared(folder);
        Look.Stack mine = new(Guid.NewGuid(), "Dawn", new PresetLocation.User(), EffectChain.Empty);
        Look.Stack local = new(Guid.NewGuid(), mine.Name, RenderSettingsSource.Stored, EffectCatalog.Standard.Initial);

        (LookLibrary moved, Fin<Unit> refused) = await RhinoHost.RunAsync((
            from settings in PlugInSettings.Stored.Read
            from opened in PlugInSettings.Stored.Held(settings with { Looks = Some(folder) })
            from saved in Seq(mine, local).IterM(look => LookLibrary.Save(doc, look))
            from placed in LookLibrary.Edit(doc, local, look => look with { Location = studio })
            from library in LookLibrary.Read(doc)
            from result in LookLibrary.Edit(doc, local, look => look with { Location = mine.Location }).Try().runFin.As()
            from removed in LookLibrary.Delete(doc, mine)
            select (library, result)).OnMainThread);

        Assert.Equal(Seq((mine.Name, mine.Location, mine.Effects.Effects), (local.Name, Some(studio), local.Effects.Effects)),
            Seq(mine.Id, local.Id).Map(id => Assert.Single(moved.FindStack(id).ToSeq())).Map(static look => (look.Name, look.Location, look.Effects.Effects)));
        Expect.FailedReason(refused, RhinoReason.Taken);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnUnconfiguredStudioIsNeitherOfferedNorAcceptedAsADestination() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        Look.Stack ink = new(Guid.NewGuid(), "Ink", new PresetLocation.Shared(folder), EffectChain.Empty);

        (LookLibrary library, Fin<Unit> refused) = await RhinoHost.RunAsync((
            from settings in PlugInSettings.Stored.Read
            from closed in PlugInSettings.Stored.Held(settings with { Looks = None })
            from read in LookLibrary.Read(doc)
            from result in LookLibrary.Save(doc, ink).Try().runFin.As()
            select (read, result)).OnMainThread);

        Assert.Equal(Seq<PresetLocation>(RenderSettingsSource.Stored, new PresetLocation.User()), library.Places);
        Expect.FailedReason(refused, FinishingReason.NoStudioFolder);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task SavingOverAnIncludedIdentityCannotBypassTheProtectionOnEditingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack included = (await RhinoHost.RunAsync(LookLibrary.Read(doc).OnMainThread)).Stacks[0];

        _ = await Expect.FailReasonAsync(LookLibrary.Save(doc, included with { Name = "Mine" }).OnMainThread, RhinoReason.Unwritable);
        _ = await Expect.FailReasonAsync(LookLibrary.Save(doc, included with { Name = "Mine", Location = RenderSettingsSource.Stored }).OnMainThread, RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(LookLibrary.Delete(doc, included).OnMainThread, RhinoReason.Unwritable);
    }

    // --- [APPLYING]

    [Fact]
    public async Task TheBareModelAndStackLooksHaveBandsButASingleFilmNeverReplacesThePicture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Single single = new(Guid.NewGuid(), "Outline", RenderSettingsSource.Stored, s_poster);
        Look.Stack stack = new(Guid.NewGuid(), "Paper", RenderSettingsSource.Stored, EffectChain.Validated([s_poster]).ThrowIfFail());
        LookLibrary library = new([.. StandardLooks.Presets.Map(static preset => Look.Of(preset).ThrowIfFail()), single, stack], []);
        Workspace room = Studio.Room(doc) with { Looks = library };
        TestStrip strip = new(new StripSource.Looks());

        Seq<Seq<TestBand>> pages = await RhinoHost.RunAsync(IO.lift(() =>
            toSeq(Range(0, strip.PageCount(room))).Map(page => (strip with { Page = page }).Bands(room).Strict()).Strict()).OnMainThread);
        Seq<TestBand> looks = pages.Bind(static page => page.Tail);

        Assert.All(pages, static page => Assert.True(page[0].Chain.IsNone));
        Assert.Equal(library.Stacks.Map(static look => look.Name), looks.Map(static band => band.Label));
        Assert.All(looks, static band => Assert.True(band.Chain.IsSome));
        Assert.Equal(Seq(s_poster), Assert.Single(looks[^1].Chain.ToSeq()).Effects);
        Assert.Contains(single, library.Fitting(s_poster.Kind));
    }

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
    public async Task ApplyingALookCreatesOneNamedUndoRecordForBothTheStackAndTheSelection() {
        const string Name = "Look Evening";
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack dawn = new(Guid.NewGuid(), "Dawn", RenderSettingsSource.Stored, EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(s_poster)).ThrowIfFail());
        Look.Stack evening = new(Guid.NewGuid(), "Evening", RenderSettingsSource.Stored,
            dawn.Effects.Applied(new EffectEdit.Insert(EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f }))).ThrowIfFail());

        (Seq<EffectEntry> before, Seq<EffectEntry> after, int added, string latest, string echoed, DocumentGrade undone, DocumentGrade redone) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from opening in EffectList.Read(doc)
            from saved in Seq(dawn, evening).IterM(look => LookLibrary.Save(doc, look))
            from first in LookLibrary.Apply(doc, dawn)
            from closing in EffectList.Read(doc)
            from library in LookLibrary.Read(doc)
            let room = Studio.Room(doc) with { Grade = new DocumentGrade(dawn.Effects, Some(dawn.Id)), Looks = library }
            let strip = new TestStrip(new StripSource.Looks())
            let band = Assert.Single(toSeq(Range(0, strip.PageCount(room))).Bind(page => (strip with { Page = page }).Bands(room)),
                item => string.Equals(item.Label, evening.Name, StringComparison.Ordinal))
            let held = doc.GetUndoRecords().Length
            let offset = RhinoApp.CommandHistoryWindowText.Length
            from picked in band.Pick
            let records = doc.GetUndoRecords()
            let history = RhinoApp.CommandHistoryWindowText[offset..]
            from back in UndoRecords.Move(doc, -1)
            from prior in DocumentGrade.Read(doc)
            from forth in UndoRecords.Move(doc, 1)
            from restored in DocumentGrade.Read(doc)
            select (opening, closing, records.Length - held, records[0].Description, history, prior, restored)).OnMainThread);

        Assert.Equal((1, Name), (added, latest));
        Assert.Single(echoed.Split('\n', StringSplitOptions.TrimEntries), static line => string.Equals(line, Name, StringComparison.Ordinal));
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
    public async Task ARejectedDropNamesTheOffendingFileAndLeavesTheValidLookAvailableForASeparateDrop() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.From(await fixtures.PathAsync("Sunroom.json")).ThrowIfFail();
        FilePath foreign = file.With(FileExtension.Create(".3dm"));
        EffectChain stack = EffectChain.Validated([s_poster with { Mix = 0.375f }]).ThrowIfFail();
        await File.WriteAllBytesAsync(file.To(), JsonSerializer.SerializeToUtf8Bytes(stack, EffectCatalog.Standard.Info), TestContext.Current.CancellationToken);
        Workspace room = Studio.Room(doc);

        Assert.Equal(foreign, Expect.FailedReason(room.Taking([file, foreign]), SkiaReason.Unfit).Subject);
        LookLibrary library = await RhinoHost.RunAsync((IO.lift(room.Taking([file])).Flatten() >> LookLibrary.Read(doc)).OnMainThread);

        Look.Stack loaded = Assert.Single(library.Stacks, static look => look.Location == Some<PresetLocation>(RenderSettingsSource.Stored));
        Assert.Equal(("Sunroom", stack.Effects), (loaded.Name, loaded.Effects.Effects));
    }
}
