using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class WorkspaceTests(Fixtures fixtures) {
    private static readonly Instant s_end = Instant.FromUtc(2026, 12, 17, 4, 30);

    // --- [RESULTS]

    [Fact]
    public void UncheckingAReadyPrintLeavesItOutWhileRecheckedAndMissingPrintsKeepTheirOwnChoice() {
        QueuedRender pool = Studio.Shot("Pool") with { Active = false };
        QueuedRender gate = Studio.Shot("Gate");
        QueuedRender court = Studio.Shot("Court");
        QueuedRender lobby = Studio.Shot("Lobby") with { Active = false };
        WorkspaceView view = new() { LeftOut = [court.Id, lobby.Id] };

        WorkspaceView kept = view.Kept([pool.Id, gate.Id, court.Id], [pool, gate, court, lobby]);

        Assert.Equal(toHashSet(Seq(pool.Id, lobby.Id)), kept.LeftOut);
    }

    [Fact]
    public async Task ResultsRejectAStalePrintByShotIdentityEvenAfterTheQueueChangesOrder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (QueuedRender gate, QueuedRender roof, QueuedRender court, QueuedRender pool, QueuedRender missing)
            = (Studio.Shot("Gate"), Studio.Shot("Roof"), Studio.Shot("Court"), Studio.Shot("Pool"), Studio.Shot("Lobby"));
        JobState finished = new JobState.Finished(s_end);
        RunReading run = new(Some(Studio.Run((gate, finished, 1), (roof, new JobState.Failed(s_end, "Missing texture"), 0), (court, finished, 1), (pool, finished, 1), (missing, finished, 1))),
            [], []) {
            Kept = toHashMap(Seq(gate, roof, court, pool).Map(shot => (shot.Id, new KeptGeneration(shot.Id, SequenceNumber.MinValue, 1L, s_end.ToDateTimeUtc())))),
        };
        Workspace room = Studio.Room(doc) with {
            Run = run,
            Queue = new ViewList([pool, court, gate, missing, roof], OutputCapture.Default),
            View = new WorkspaceView { LeftOut = [court.Id] },
        };

        Assert.Equal(Some("Missing texture"), run.Skipped(roof.Id));
        Assert.Equal(Some(pool), run.JobOf(pool.Id).Map(static job => job.Entry));
        Assert.True(run.JobOf(Guid.NewGuid()).IsNone);
        Assert.Equal(Seq(pool, gate), room.CloseSheet().Deliverable);
    }

    [Fact]
    public async Task OnlyANewFinishedRunReopensItsResultsAndFailedPrintsRemainVisible() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = Studio.Shot("Pool");
        Workspace room = Studio.Room(doc) with { Queue = ViewList.Empty.Added(shot) };
        HashMap<Guid, KeptGeneration> print = [(shot.Id, new KeptGeneration(shot.Id, SequenceNumber.MinValue, 1L, DateTime.UnixEpoch))];
        Workspace After(JobState state, HashMap<Guid, KeptGeneration> prints) => room with {
            Run = room.Run with { Work = Some(Studio.Run((shot, state, prints.Count))), Kept = print, RunPrints = prints },
        };
        Workspace results = After(new JobState.Finished(s_end), print);
        Workspace failed = After(new JobState.Failed(s_end, "Out of memory"), []);

        Assert.True(failed.ShowsResults);
        Assert.Equal(shot, Assert.Single(Assert.Single(QueueSession.SheetEntries.Member.Read(failed).ToSeq())));
        Assert.Empty(failed.Deliverable);
        Assert.False(After(new JobState.Cancelled(s_end), print).ShowsSheet);
        Assert.True(results.ShowsResults);
        Assert.Equal(shot, Assert.Single(results.Deliverable));
        Workspace closed = results.CloseSheet();
        Workspace browsing = closed with { Run = room.Run, View = closed.View with { Tool = Some<PictureTool>(new PictureTool.Sheet(Some(shot.Id))) } };
        Assert.True(browsing.ShowsSheet);
        Assert.False(browsing.ShowsResults);
        Workspace returned = browsing.CloseSheet() with { Run = results.Run };
        Assert.False(returned.ShowsSheet);
        Assert.True((returned with { Run = After(new JobState.Finished(s_end), print).Run }).ShowsResults);
    }

    // --- [PICTURES]

    [Fact]
    public async Task AViewWithALookOfItsOwnShowsItAfterAPreviewAndKeepsAnEditFromTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectChain document = EffectCatalog.Standard.Initial;
        EffectChain Printed(float mix) => document.Applied(new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default) with { Mix = mix })).ThrowIfFail();
        EffectChain hovered = Printed(0.75f);
        Look.Stack look = new(Guid.NewGuid(), "Ink", RenderSettingsSource.Stored, Printed(0.25f));
        QueuedRender view = Studio.Shot("Pool") with { Look = Some(look.Id) };
        Workspace plain = Studio.Room(doc) with {
            Looks = new([look], []),
            Queue = new ViewList([view], OutputCapture.Default),
            View = new WorkspaceView { Entry = Some(view.Id), Plain = true, Preview = Some<PicturePreview>(new PicturePreview.Chain(hovered)) },
        };
        Workspace released = plain with { View = plain.View with { Plain = false } };
        Workspace left = released with { View = released.View with { Preview = None } };
        Workspace edited = left with { Stack = hovered };
        SessionView picture = Docked(PanelInterface.Picture);

        Assert.Equal(new PictureKind.Graded(EffectChain.Empty), plain.Shown(picture));
        Assert.Equal(new PictureKind.Graded(hovered), released.Shown(picture));
        Assert.Equal(new PictureKind.Graded(look.Effects), left.Shown(picture));
        Assert.Equal((hovered, document, Some(look.Id)), (edited.ViewStack.ThrowIfFail(), edited.Grade.Stack, edited.ActiveLook));
        Assert.Equal([view], (edited with { Stack = look.Effects }).Queue.Entries);
        Assert.Equal(new PictureKind.Graded(look.Effects), released.Shown(Docked(PanelInterface.Views)));
        Assert.Equal(look.Effects.Effects, plain.ViewStack.ThrowIfFail().Effects);
        Assert.Equal(document.Effects, (left with { View = left.View with { Entry = None } }).ViewStack.ThrowIfFail().Effects);
    }

    // --- [PANEL]

    [Fact]
    public async Task EscapeClosesEditorsToolAndFilmsRevealsTheHiddenPanelAndLeavesTheRunGoing() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = Studio.Shot("Pool");
        Workspace room = Studio.Room(doc);
        Guid first = Assert.Single(room.Stack.Effects.OfType<Effect<ImageFormation>>()).Id;
        Guid last = Assert.Single(room.Stack.Effects.OfType<Effect<OutputDither>>()).Id;
        FilePath file = FilePath.From(await fixtures.PathAsync("Garden.exr")).ThrowIfFail();
        WorkspaceView view = new() {
            Open = [first, last],
            OutputProof = Some<OutputProof>(new OutputProof.Planned(file, new FileIdentity.Companion(new OutputExport.StMap(), None, None))),
            Naming = Some(new Look.Stack(Guid.NewGuid(), "Mist", RenderSettingsSource.Stored, room.Stack)),
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks()))),
        };
        Workspace running = room with {
            Queue = room.Queue.Added(shot),
            Run = room.Run with { Work = Some(Studio.Run((shot, new JobState.Rendering(new WorkerId("studio", 1, s_end)), 0))) },
        };
        Atom<WorkspaceView> current = Atom(view);
        Atom<bool> hidden = Atom(value: true);
        Option<IO<Unit>> Escape(Key page)
            => (running with { View = current.Value }).Cancelled(Docked(page) with { Hidden = hidden.Value },
                hidden.Value ? Some(hidden.SwapIO(static _ => false).Map(unit)) : None, change => current.SwapIO(change).Map(unit));

        _ = await RhinoHost.RunAsync(Assert.Single(Escape(PanelInterface.Picture).ToSeq()));
        Assert.False(hidden.Value);
        Assert.Equal(view, current.Value);
        WorkspaceView unnamed = view with { Naming = None };
        WorkspaceView uninspected = unnamed with { OutputProof = None };
        WorkspaceView picture = uninspected with { Tool = None };
        Seq<(Key Page, WorkspaceView View)> expected = [
            (PanelInterface.Picture, unnamed), (PanelInterface.Files, uninspected), (PanelInterface.Picture, picture),
            (PanelInterface.Picture, picture with { Open = [first] }), (PanelInterface.Picture, picture with { Open = [] }),
        ];
        Seq<WorkspaceView> steps = await RhinoHost.RunAsync(expected.MapM(step =>
            IO.lift(() => Assert.Single(Escape(step.Page).ToSeq())).Flatten().Bind(_ => current.ValueIO)));

        Assert.Equal(expected.Map(static step => step.View), steps);
        Assert.True(Escape(PanelInterface.Picture).IsNone);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task DuplicateSelectsTheNewCopyBesideTheOriginal() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender source = Studio.Shot("Terrace");
        Workspace after = await RhinoHost.RunAsync((
            from queued in ViewList.Of(doc).Write(new Commit<ViewList>("Queue Terrace", queue => queue.Added(source)))
            from selected in Workspace.Write(doc, view => view with { Entry = Some(source.Id) })
            from shown in Workspace.Read(doc)
            let duplicate = Assert.Single(ViewRows.Entries.Face(shown, source).Actions.OfType<Command<QueuedRender>.Run>(), static action => action.Name == Some("Duplicate"))
            from copied in IO.lift(duplicate.Effect(source)).Flatten()
            from result in Workspace.Read(doc)
            select result).OnMainThread);

        QueuedRender copy = Assert.Single(after.Queue.Entries.Tail);
        Assert.Equal((Some("Terrace copy"), Some(copy.Id)), (copy.Name, after.View.Entry));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TheDarkroomCommandReselectsTheSameSessionAfterChangingTabs() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<Unit> open = Macro.Of(FinishingPanel.Interface.Open).Run(doc);
        IO<bool> visible = FinishingPanel.Definition.Host.Visible(doc, isSelectedTab: true);

        (bool same, PanelState inactive, bool hidden, PanelState reopened, bool selected) = await RhinoHost.RunAsync((
            from opened in FinishingPanel.Interface.Show(doc, expand: true)
            from present in visible
            from ready in IO.lift(() => Assert.True(present, "The Darkroom panel did not open"))
            let changes = HostEvent.Of(opened.Session.Changed)
            from closed in RhinoHost.Observed(changes.Choose(static state => state.Layout.Panel != PanelState.Docked ? Some(state.Layout.Panel) : None),
                IO.lift(() => Rhino.UI.Panels.OpenPanel(Rhino.UI.PanelIds.Layers, makeSelectedPanel: true)))
            from shown in visible
            from again in FinishingPanel.Interface.Show(doc)
            from restored in RhinoHost.Observed(changes.Choose(state => state.Layout.Panel != closed ? Some(state.Layout.Panel) : None), open)
            from active in visible
            from left in FinishingPanel.Interface.Toggle(doc, PanelState.Closed)
            select (ReferenceEquals(opened.Session, again.Session), closed, !shown, restored, active)).OnMainThread);

        Assert.True(same);
        Assert.Equal((PanelState.Closed, true), (inactive, hidden));
        Assert.Equal((PanelState.Docked, true), (reopened, selected));
    }

    // --- [FIXTURES]

    private static SessionView Docked(Key page) => new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, page, Hidden: false);
}
