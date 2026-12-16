using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.UI.Editing;
using Rhino;
using Rhino.FileIO;
using Xunit;

namespace Darkroom.Tests;

[Collection<RenderCollection>]
public sealed class LookTests(Fixtures fixtures) {
    [Fact]
    public void MovingALookChecksTheDestinationWithoutShadowingTheUsersOwnCopy() {
        Look.Stack mine = new(Guid.NewGuid(), "Dusk", LookPlace.Library, EffectChain.Empty);
        Look.Stack local = new(Guid.NewGuid(), mine.Name, LookPlace.Document, EffectCatalog.Standard.Initial);
        LookLibrary library = LookLibrary.Validated([.. StandardLooks.All, mine, local], hasStudioFolder: false).ThrowIfFail();

        Expect.FailedReason(library.Applied(new LookEdit.Moved(local.Id, LookPlace.Library)), DarkroomReason.Duplicate);
        Expect.FailedReason(library.Applied(new LookEdit.Moved(local.Id, LookPlace.Studio)), DarkroomReason.NoStudioFolder);
        Expect.FailedReason(library.Applied(new LookEdit.Deleted(StandardLooks.Stacks[0].Id)), DarkroomReason.Included);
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
    public async Task OneUndoRestoresBothThePreviousFilmStackAndItsLookName() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Look.Stack first = new(Guid.NewGuid(), "Dawn", LookPlace.Document, EffectCatalog.Standard.Initial);
        Effect grain = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<FilmGrain>>()).First;
        Look.Stack next = new(Guid.NewGuid(), "Evening", LookPlace.Document, first.Effects.Applied(new EffectEdit.Insert(grain)).ThrowIfFail());
        _ = await RhinoHost.RunAsync((
            from enabled in IO.lift(() => doc.UndoRecordingEnabled = true)
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(first), first.Name)
            from added in LookLibrary.Edit(doc, new LookEdit.Saved(next), next.Name)
            from initial in LookLibrary.Apply(doc, first, first.Name)
            from changed in LookLibrary.Apply(doc, next, next.Name)
            select unit).OnMainThread);

        (bool undone, EffectChain before, Seq<Option<Guid>> previous, bool redone, EffectChain after, Seq<Option<Guid>> current) =
            await RhinoHost.RunAsync((
                from undo in IO.lift(doc.Undo)
                from prior in EffectList.State<DarkroomEffect, EffectChain>(doc)
                from name in LookLibrary.ActiveLook(doc).Read
                from redo in IO.lift(doc.Redo)
                from restored in EffectList.State<DarkroomEffect, EffectChain>(doc)
                from active in LookLibrary.ActiveLook(doc).Read
                select (undo, prior, name, redo, restored, active)).OnMainThread);

        Assert.True(undone);
        Assert.Equal(Some(first.Id), Assert.Single(previous));
        Assert.DoesNotContain(before.Effects, effect => effect.Id == grain.Id);
        Assert.True(redone);
        Assert.Equal(Some(next.Id), Assert.Single(current));
        Assert.Contains(after.Effects, effect => effect.Id == grain.Id);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task RestoringASnapshotBringsBackTheEditedFilmAndTheLookItDepartedFrom() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateName name = StateName.Validated("BlueHour").ThrowIfFail();
        Look.Stack baseLook = new(Guid.NewGuid(), "Blue hour", LookPlace.Document, EffectCatalog.Standard.Initial);
        Effect extra = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First with { Mix = 0.25f };
        Look.Stack other = new(Guid.NewGuid(), "Day", LookPlace.Document, EffectChain.Empty);

        (EffectChain restored, Seq<Option<Guid>> active) = await RhinoHost.RunAsync((
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(baseLook), baseLook.Name)
            from added in LookLibrary.Edit(doc, new LookEdit.Saved(other), other.Name)
            from applied in LookLibrary.Apply(doc, baseLook, baseLook.Name)
            from edited in StackEffect.Of<DarkroomEffect>(doc).Write(new Commit<EffectChain>("Posterize", stack => stack.Applied(new EffectEdit.Insert(extra))))
            from captured in NamedStates.Apply(doc, [new SnapshotState(name)])
            from replaced in LookLibrary.Apply(doc, other, other.Name)
            from recalled in NamedStates.Apply(doc, [new SnapshotRestore(name)])
            from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from selected in LookLibrary.ActiveLook(doc).Read
            select (stack, selected)).OnMainThread);

        Assert.Equal(Some(baseLook.Id), Assert.Single(active));
        Assert.Equal(0.25f, Assert.Single(restored.Effects.OfType<Effect<Posterize>>()).Mix);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ReopeningTheModelResolvesTheRenamedLookAndRetainsTheExportOmissionByFilmIdentity() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath file = FilePath.From(Path.Combine(folder.FullName, "Courtyard.3dm")).ThrowIfFail();
        Effect film = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        Look.Stack look = new(Guid.NewGuid(), "Warm", LookPlace.Document,
            EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(film)).ThrowIfFail());
        QueuedRender shot = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Gate"), Look = Some(look.Id) };
        OutputTarget layered = new OutputTarget.Layered(OutputDepth.UInt16).ToggledLayer(new LayerKey.Effect(film.Id));
        OutputCapture output = OutputCapture.Default with { Targets = [layered], Naming = [NameField.View, NameField.Look] };
        RenderQueue queue = new([shot], output) { Place = QueuePlace.OtherRhino };

        (FileOutput destination, EffectChain stack, OutputTarget target, QueuePlace place) = await RhinoHost.RunAsync((
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(look), "Save Warm")
            from scheduled in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Queue Gate", _ => queue))
            from renamed in LookLibrary.Edit(doc, new LookEdit.Renamed(look.Id, "Dawn"), "Rename Warm")
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true })
            from written in IO.lift(() => Assert.True(doc.Write3dmFile(file.To(), options)))
            from result in new DocumentSource.Read(file).Use(copy =>
                from held in RenderQueue.Read(copy)
                from libraries in LookLibrary.Of(copy).Read
                let library = Assert.Single(libraries)
                let view = Assert.Single(held.Entries)
                from named in IO.lift(held.Output.Scoped(copy, library, None, EffectChain.Empty)(view))
                select (named, view.Stack(library, EffectChain.Empty), Assert.Single(held.Output.Targets), held.Place))
            select result).Bracket().OnMainThread);

        Assert.Equal(["Gate", "Dawn"], destination.Scope.Map(static part => part.To()).ToArray());
        Effect<Posterize> restored = Assert.Single(stack.Effects.OfType<Effect<Posterize>>());
        Assert.Contains(new LayerKey.Effect(restored.Id), Assert.IsType<OutputTarget.Layered>(target).Omitted);
        Assert.Equal(QueuePlace.OtherRhino, place);
    }
}
