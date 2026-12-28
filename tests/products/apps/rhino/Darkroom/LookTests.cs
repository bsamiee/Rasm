using System.Text.Json;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Print;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Files;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class LookTests(Fixtures fixtures) {
    [Fact]
    public void MovingALookHonorsTheDestinationNamespaceEvenWhenStudioAndPersonalLooksAreBothVisible() {
        Look.Stack mine = new(Guid.NewGuid(), "Dusk", LookPlace.Library, EffectChain.Empty);
        Look.Stack local = new(Guid.NewGuid(), mine.Name, LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, mine, local], hasStudioFolder: true).ThrowIfFail();
        LookLibrary moved = library.Applied(new LookEdit.Moved(local.Id, LookPlace.Studio)).ThrowIfFail();

        Assert.Equal(mine, Assert.Single(moved.Find(mine.Id).ToSeq()));
        Assert.Equal(local with { Place = LookPlace.Studio }, Assert.Single(moved.Find(local.Id).ToSeq()));
        Expect.FailedReason(moved.Applied(new LookEdit.Moved(local.Id, LookPlace.Library)), FinishingReason.Duplicate);
    }

    [Fact]
    public void AnUnconfiguredStudioIsNeitherOfferedNorAcceptedAsADestination() {
        Look.Stack local = new(Guid.NewGuid(), "Ink", LookPlace.Document, EffectChain.Empty);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, local], hasStudioFolder: false).ThrowIfFail();

        Assert.Equal(Seq(LookPlace.Document, LookPlace.Library), library.SavePlaces);
        Expect.FailedReason(library.Applied(new LookEdit.Moved(local.Id, LookPlace.Studio)), FinishingReason.NoStudioFolder);
    }

    [Fact]
    public void SavingOverAnIncludedIdentityCannotBypassTheProtectionOnEditingIt() {
        Look.Stack included = StandardLooks.Stacks[0];
        LookLibrary library = LookLibrary.Validated(StandardLooks.All, hasStudioFolder: false).ThrowIfFail();

        Expect.FailedReason(library.Applied(new LookEdit.Saved(included with { Name = "Mine" })), FinishingReason.Included);
        Expect.FailedReason(library.Applied(new LookEdit.Deleted(included.Id)), FinishingReason.Included);
    }

    [Fact]
    public async Task TheBareModelAndStackLooksHaveBandsButASingleFilmNeverReplacesThePicture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = EffectSamples.Entry(Posterize.Default);
        Look.Single single = new(Guid.NewGuid(), "Outline", LookPlace.Document, film);
        Look.Stack stack = new(Guid.NewGuid(), "Paper", LookPlace.Document, EffectChain.Validated([film]).ThrowIfFail());
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, single, stack], hasStudioFolder: false).ThrowIfFail();
        Workspace workspace = Studio.Room(doc) with { Looks = library };
        TestStrip strip = new(new StripSource.Looks());
        Seq<Seq<TestBand>> pages = await RhinoHost.RunAsync(IO.lift(() =>
            toSeq(Enumerable.Range(0, strip.PageCount(workspace))).Map(page => (strip with { Page = page }).Bands(workspace).Strict()).Strict()).OnMainThread);
        Seq<TestBand> looks = pages.Bind(static page => page.Tail);

        Assert.All(pages, static page => Assert.True(page[0].Chain.IsNone));
        Assert.Equal(library.Stacks.Map(static look => look.Name), looks.Map(static band => band.Label));
        Assert.All(looks, static band => Assert.True(band.Chain.IsSome));
        Assert.Equal(Seq(film), Assert.Single(looks[looks.Count - 1].Chain.ToSeq()).Effects);
        Assert.Contains(single, library.Fitting(film.Kind));
    }

    [Fact]
    public void ApplyingAnotherMonitorsLookCannotChangeTheCurrentDisplayTransform() {
        Effect<ImageFormation> formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        EffectChain here = EffectChain.Validated([formation with { State = formation.State with { Device = Some(DisplayDevice.DisplayP3) } }]).ThrowIfFail();
        Effect film = EffectSamples.Entry(Posterize.Default);
        Look.Stack there = new(Guid.NewGuid(), "Print", LookPlace.Document, EffectChain.Validated([
            formation with { State = formation.State with { Device = Some(DisplayDevice.Srgb) } }, film,
        ]).ThrowIfFail());

        EffectChain applied = there.On(here).ThrowIfFail();

        Assert.Equal(Some(DisplayDevice.DisplayP3), Assert.Single(applied.Effects.OfType<Effect<ImageFormation>>()).State.Device);
        Assert.Contains(film, applied.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ApplyingALookCreatesOneNamedUndoRecordForBothTheStackAndTheSelection() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack first = new(Guid.NewGuid(), "Dawn", LookPlace.Document,
            EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default))).ThrowIfFail());
        Effect<FilmGrain> grain = EffectSamples.Entry(FilmGrain.Default with { Intensity = 0.25f });
        Look.Stack next = new(Guid.NewGuid(), "Evening", LookPlace.Document, first.Effects.Applied(new EffectEdit.Insert(grain)).ThrowIfFail());
        const string Name = "Look Evening";
        (Seq<EffectEntry> initialEffects, Seq<EffectEntry> seededEffects, int count, int total, string latest, string echoed, EffectChain priorStack, Option<Guid> priorLook,
            EffectChain restoredStack, Option<Guid> activeLook) = await RhinoHost.RunAsync((
            from enabled in Scopes.Changed(() => doc.UndoRecordingEnabled, value => doc.UndoRecordingEnabled = value, value: true)
            from beforeSeeding in EffectList.Read(doc)
            from saved in LookStorage.Edit(doc, new LookEdit.Saved(first), first.Name)
            from added in LookStorage.Edit(doc, new LookEdit.Saved(next), next.Name)
            from initial in LookLibrary.Apply(doc, first, first.Name)
            from afterSeeding in EffectList.Read(doc)
            from library in LookLibrary.Read(doc)
            let workspace = Studio.Room(doc) with { Looks = library, ActiveLook = Some(first.Id) }
            let strip = new TestStrip(new StripSource.Looks())
            let band = Assert.Single(toSeq(Enumerable.Range(0, strip.PageCount(workspace))).Bind(page => (strip with { Page = page }).Bands(workspace)),
                item => string.Equals(item.Label, next.Name, StringComparison.Ordinal))
            let before = doc.GetUndoRecords().Length
            let offset = RhinoApp.CommandHistoryWindowText.Length
            from changed in IO.lift(band.Pick(workspace)).Flatten()
            let records = doc.GetUndoRecords()
            let echo = RhinoApp.CommandHistoryWindowText[offset..]
            from undone in UndoRecords.Undo(doc)
            from prior in DocumentGrade.Read(doc)
            from redone in UndoRecords.Redo(doc)
            from restored in DocumentGrade.Read(doc)
            select (beforeSeeding, afterSeeding, before, records.Length, records[0].Description, echo, prior.Stack, prior.ActiveLook,
                restored.Stack, restored.ActiveLook)).OnMainThread);

        Guid darkroom = typeof(GradeEffect).GUID;
        Assert.Single(seededEffects, entry => entry.Id == darkroom);
        Assert.Equal(initialEffects.Filter(entry => entry.Id != darkroom), seededEffects.Filter(entry => entry.Id != darkroom));
        Assert.Equal(count + 1, total);
        Assert.Equal(Name, latest);
        Assert.Single(echoed.Split('\n', StringSplitOptions.TrimEntries), static line => string.Equals(line, Name, StringComparison.Ordinal));
        Assert.Equal(Some(first.Id), priorLook);
        Assert.Equal(first.Effects.Effects, priorStack.Effects);
        Assert.Equal(Some(next.Id), activeLook);
        Assert.Equal(next.Effects.Effects, restoredStack.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TwoFilmsSharingAMissingTableWarnOnceAndTheIndependentFilmStillApplies() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string absent = await fixtures.PathAsync("Absent.cube");
        Effect<ColorLut> tint = EffectSamples.Entry(ColorLut.Default with { Lut = Some(absent) }, EffectStage.SceneLight);
        Effect second = tint with { Id = Guid.NewGuid() };
        Effect independent = EffectSamples.Entry(Posterize.Default);
        Look.Stack look = new(Guid.NewGuid(), "Outside", LookPlace.Document,
            EffectChain.Validated([tint, second, independent]).ThrowIfFail());

        (string history, EffectChain applied) = await RhinoHost.RunAsync((
            from saved in LookStorage.Edit(doc, new LookEdit.Saved(look), look.Name)
            let offset = RhinoApp.CommandHistoryWindowText.Length
            from changed in LookLibrary.Apply(doc, look, look.Name)
            from stack in EffectList.State<GradeEffect, EffectChain>(doc)
            select (RhinoApp.CommandHistoryWindowText[offset..], stack)).OnMainThread);

        Assert.Single(history.Split('\n'), line => line.Contains(Path.GetFileName(absent), StringComparison.Ordinal));
        Assert.Equal(Seq(tint with { On = false }, second with { On = false }, independent), applied.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARejectedDropNamesTheOffendingFileAndLeavesTheValidLookAvailableForASeparateDrop() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.From(await fixtures.PathAsync("Sunroom.json")).ThrowIfFail();
        FilePath foreign = file.With(FileExtension.Create(".3dm"));
        Effect poster = EffectSamples.Entry(Posterize.Default) with { Mix = 0.375f };
        EffectChain stack = EffectChain.Validated([poster]).ThrowIfFail();
        await File.WriteAllBytesAsync(file.To(), JsonSerializer.SerializeToUtf8Bytes(stack, EffectCatalog.Standard.Info), TestContext.Current.CancellationToken);
        Workspace workspace = Studio.Room(doc);

        Assert.Equal(foreign, Expect.FailedReason(workspace.Taking([file, foreign]), Rasm.Skia.SkiaReason.Unfit).Subject);
        (LookLibrary earlier, LookLibrary later) = await RhinoHost.RunAsync((
            from before in LookLibrary.Read(doc)
            from drop in IO.lift(workspace.Taking([file]))
            from applied in drop
            from after in LookLibrary.Read(doc)
            select (before, after)).OnMainThread);

        Assert.DoesNotContain(earlier.Stacks, static look => look.Place == LookPlace.Document);
        Look.Stack loaded = Assert.Single(later.Stacks, static look => look.Place == LookPlace.Document);
        Assert.Equal(Path.GetFileNameWithoutExtension(file.To()), loaded.Name);
        Assert.Equal(stack.Effects, loaded.Effects.Effects);
    }
}
