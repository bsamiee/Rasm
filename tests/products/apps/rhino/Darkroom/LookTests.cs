using System.Globalization;
using System.Text.Json;
using Darkroom.Interface;
using Darkroom.Looks;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

[Collection<Renders>]
public sealed class LookTests(Fixtures fixtures) {
    [Fact]
    public void MovingALookHonorsTheDestinationNamespaceEvenWhenStudioAndPersonalLooksAreBothVisible() {
        Look.Stack mine = new(Guid.NewGuid(), "Dusk", LookPlace.Library, EffectChain.Empty);
        Look.Stack local = new(Guid.NewGuid(), mine.Name, LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, mine, local], hasStudioFolder: true).ThrowIfFail();
        LookLibrary moved = library.Applied(new LookEdit.Moved(local.Id, LookPlace.Studio)).ThrowIfFail();

        Assert.Equal(mine, Assert.Single(moved.Find(mine.Id).ToSeq()));
        Assert.Equal(local with { Place = LookPlace.Studio }, Assert.Single(moved.Find(local.Id).ToSeq()));
        Expect.FailedReason(moved.Applied(new LookEdit.Moved(local.Id, LookPlace.Library)), DarkroomReason.Duplicate);
    }

    [Fact]
    public void AnUnconfiguredStudioIsNeitherOfferedNorAcceptedAsADestination() {
        Look.Stack local = new(Guid.NewGuid(), "Ink", LookPlace.Document, EffectChain.Empty);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, local], hasStudioFolder: false).ThrowIfFail();

        Assert.Equal(Seq(LookPlace.Document, LookPlace.Library), library.SavePlaces);
        Expect.FailedReason(library.Applied(new LookEdit.Moved(local.Id, LookPlace.Studio)), DarkroomReason.NoStudioFolder);
    }

    [Fact]
    public void SavingOverAnIncludedIdentityCannotBypassTheProtectionOnEditingIt() {
        Look.Stack included = StandardLooks.Stacks[0];
        LookLibrary library = LookLibrary.Validated(StandardLooks.All, hasStudioFolder: false).ThrowIfFail();

        Expect.FailedReason(library.Applied(new LookEdit.Saved(included with { Name = "Mine" })), DarkroomReason.Included);
        Expect.FailedReason(library.Applied(new LookEdit.Deleted(included.Id)), DarkroomReason.Included);
    }

    [Fact]
    public async Task TheBareModelAndStackLooksHaveBandsButASingleFilmNeverReplacesThePicture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        Look.Single single = new(Guid.NewGuid(), "Outline", LookPlace.Document, film);
        Look.Stack stack = new(Guid.NewGuid(), "Paper", LookPlace.Document, EffectChain.Validated([film]).ThrowIfFail());
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, single, stack], hasStudioFolder: false).ThrowIfFail();
        DarkroomState room = Studio.Room(doc) with { Looks = library };
        Seq<TestBand> bands = new TestStrip(new StripSource.Looks()).Bands(room);

        Assert.True(bands[0].Chain.IsNone);
        Assert.All(bands.Tail, static band => Assert.True(band.Chain.IsSome));
        Assert.DoesNotContain(bands, band => string.Equals(band.Label, single.Name, StringComparison.Ordinal));
        Assert.Equal(stack.Effects.Effects, Assert.Single(Assert.Single(bands, band => string.Equals(band.Label, stack.Name, StringComparison.Ordinal)).Chain.ToSeq()).Effects);
        Assert.Contains(single, library.Fitting(film.Kind));
    }

    [Fact]
    public void ApplyingAnotherMonitorsLookCannotChangeTheCurrentDisplayTransform() {
        Effect<ImageFormation> formation = Assert.Single(EffectCatalog.Standard.Initial.Effects.OfType<Effect<ImageFormation>>());
        EffectChain here = EffectChain.Validated([formation with { State = formation.State with { Device = Some(DisplayDevice.DisplayP3) } }]).ThrowIfFail();
        Effect film = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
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
        Look.Stack first = new(Guid.NewGuid(), "Dawn", LookPlace.Document, EffectCatalog.Standard.Initial);
        Effect<FilmGrain> grain = new(Guid.NewGuid(), Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>()),
            FilmGrain.Default with { Intensity = 0.25f });
        Look.Stack next = new(Guid.NewGuid(), "Evening", LookPlace.Document, first.Effects.Applied(new EffectEdit.Insert(grain)).ThrowIfFail());
        string name = DarkroomWords.AppliedLook(next.Name, CultureInfo.InvariantCulture);
        (int count, int total, string latest, string echoed, bool undone, EffectChain priorStack, Seq<Option<Guid>> priorLook, bool redone,
            EffectChain restoredStack, Seq<Option<Guid>> activeLook) = await RhinoHost.RunAsync((
            from enabled in IO.lift(() => doc.UndoRecordingEnabled = true)
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(first), first.Name)
            from added in LookLibrary.Edit(doc, new LookEdit.Saved(next), next.Name)
            from initial in LookLibrary.Apply(doc, first, first.Name)
            let before = doc.GetUndoRecords().Length
            let offset = RhinoApp.CommandHistoryWindowText.Length
            from changed in LookLibrary.Apply(doc, next, name)
            let records = doc.GetUndoRecords()
            let echo = RhinoApp.CommandHistoryWindowText[offset..]
            from undo in IO.lift(doc.Undo)
            from prior in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from previous in LookLibrary.ActiveLook(doc).Read
            from redo in IO.lift(doc.Redo)
            from restored in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from active in LookLibrary.ActiveLook(doc).Read
            select (before, records.Length, records[0].Description, echo, undo, prior, previous, redo, restored, active)).OnMainThread);

        Assert.Equal(count + 1, total);
        Assert.Equal(name, latest);
        Assert.Single(echoed.Split('\n', StringSplitOptions.TrimEntries), line => string.Equals(line, name, StringComparison.Ordinal));
        Assert.True(undone);
        Assert.Equal(Some(first.Id), Assert.Single(priorLook));
        Assert.Equal(first.Effects.Effects, priorStack.Effects);
        Assert.True(redone);
        Assert.Equal(Some(next.Id), Assert.Single(activeLook));
        Assert.Equal(next.Effects.Effects, restoredStack.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TwoFilmsSharingAMissingTableWarnOnceAndTheIndependentFilmStillApplies() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string absent = await fixtures.PathAsync("Absent.cube");
        EffectKind<ColorLut> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<ColorLut>>(), static item => item.Stage == EffectStage.SceneLight);
        Effect<ColorLut> tint = new(Guid.NewGuid(), kind, ColorLut.Default with { Lut = Some(absent) });
        Effect independent = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        Look.Stack look = new(Guid.NewGuid(), "Outside", LookPlace.Document,
            EffectChain.Validated([tint, tint with { Id = Guid.NewGuid() }, independent]).ThrowIfFail());

        (string history, EffectChain applied) = await RhinoHost.RunAsync((
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(look), look.Name)
            let offset = RhinoApp.CommandHistoryWindowText.Length
            from changed in LookLibrary.Apply(doc, look, look.Name)
            from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            select (RhinoApp.CommandHistoryWindowText[offset..], stack)).OnMainThread);

        Assert.Single(history.Split('\n'), line => line.Contains(Path.GetFileName(absent), StringComparison.Ordinal));
        Assert.Contains(independent, applied.Effects);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ARejectedDropNamesTheOffendingFileAndLeavesTheValidLookAvailableForASeparateDrop() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath file = FilePath.Create(await fixtures.PathAsync("Sunroom.json"));
        FilePath foreign = file.With(FileExtension.Create(".3dm"));
        Effect poster = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First with { Mix = 0.375f };
        EffectChain stack = EffectChain.Validated([poster]).ThrowIfFail();
        await File.WriteAllBytesAsync(file.To(), JsonSerializer.SerializeToUtf8Bytes(stack, EffectCatalog.Standard.Info), TestContext.Current.CancellationToken);
        DarkroomState room = Studio.Room(doc);

        (object? subject, LookLibrary earlier, LookLibrary later) = await RhinoHost.RunAsync((
            from rejected in IO.lift(() => Expect.FailedReason(room.Taking([file, foreign]), Rasm.UI.UIReason.Unfit))
            from before in LookLibrary.Of(doc).Read
            from drop in IO.lift(room.Taking([file]))
            from applied in drop
            from after in LookLibrary.Of(doc).Read
            select (rejected.Subject, Before: Assert.Single(before), After: Assert.Single(after))).OnMainThread);

        Assert.Equal(foreign, subject);
        Assert.DoesNotContain(earlier.Stacks, static look => look.Place == LookPlace.Document);
        Look.Stack loaded = Assert.Single(later.Stacks, static look => look.Place == LookPlace.Document);
        Assert.Equal(Path.GetFileNameWithoutExtension(file.To()), loaded.Name);
        Assert.Equal(stack.Effects, loaded.Effects.Effects);
    }
}
