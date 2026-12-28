using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ResultsTests(Fixtures fixtures) {
    [Fact]
    public void UncheckingAReadyPrintLeavesItOutWhileRecheckedAndMissingPrintsKeepTheirOwnChoice() {
        QueuedRender pool = QueuedRender.Of(new RenderView.Named("Pool")) with { Active = false };
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        QueuedRender court = QueuedRender.Of(new RenderView.Named("Court"));
        QueuedRender lobby = QueuedRender.Of(new RenderView.Named("Lobby")) with { Active = false };
        WorkspaceView view = new() { LeftOut = [court.Id, lobby.Id] };

        WorkspaceView kept = view.Kept([pool.Id, gate.Id, court.Id], [pool, gate, court, lobby]);

        Assert.Equal(toHashSet(Seq(pool.Id, lobby.Id)), kept.LeftOut);
    }

    [Fact]
    public async Task DeliveryTakesTheKeptViewsInTheListsOrderAndLeavesOutTheFailedAndTheUncheckedOnes() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender court = QueuedRender.Of(new RenderView.Named("Court"));
        QueuedRender pool = QueuedRender.Of(new RenderView.Named("Pool"));
        QueuedRender missing = QueuedRender.Of(new RenderView.Named("Lobby"));
        Instant end = Instant.FromUtc(2026, 12, 17, 4, 30);
        JobState finished = new JobState.Finished(end);
        RunReading run = new(Some(Studio.Run((gate, finished, 1), (roof, new JobState.Failed(end, "Missing texture"), 0), (court, finished, 1), (pool, finished, 1), (missing, finished, 1))),
            new RenderFindings([]), [pool.Id, court.Id, gate.Id, missing.Id, roof.Id]) {
            Kept = toHashMap(Seq(gate, roof, court, pool).Map(shot =>
                (shot.Id, new KeptGeneration(shot.Id, SequenceNumber.MinValue, 1L, end.ToDateTimeUtc())))),
        };
        Workspace workspace = Studio.Room(doc) with {
            Run = run,
            Queue = new ViewList([pool, court, gate, missing, roof], OutputCapture.Default),
            View = new WorkspaceView { LeftOut = [court.Id] },
        };

        Assert.Equal(Some("Missing texture"), run.Skipped(roof.Id));
        Assert.True(run.TakeOf(Guid.NewGuid()).IsNone);
        Assert.Equal(Seq(pool, gate), workspace.CloseSheet().Deliverable);
    }

    [Fact]
    public async Task OnlyANewFinishedRunOpensItsResultsAndAFailedViewStaysOnThem() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        Workspace workspace = Studio.Room(doc);
        Instant end = Instant.FromUtc(2026, 12, 17, 4, 30);
        KeptGeneration print = new(shot.Id, SequenceNumber.MinValue, 1L, DateTime.UnixEpoch);
        RunReading run = workspace.Run with { Work = Some(Studio.Run((shot, new JobState.Finished(end), 1))), Kept = [(shot.Id, print)], RunPrints = [(shot.Id, print)] };
        Workspace results = workspace with { Run = run, Queue = workspace.Queue.Added(shot) };
        Workspace failed = results with { Run = run with { Work = Some(Studio.Run((shot, new JobState.Failed(end, "Out of memory"), 0))), RunPrints = [] } };

        Assert.True(failed.ShowsResults);
        Assert.Equal(shot, Assert.Single(Assert.Single(QueueSession.SheetEntries.Member.Read(failed).ToSeq())));
        Assert.Empty(failed.Deliverable);
        Assert.False((results with { Run = run with { Work = Some(Studio.Run((shot, new JobState.Cancelled(end), 0))) } }).ShowsSheet);
        Assert.True(results.ShowsResults);
        Assert.Equal(shot, Assert.Single(results.Deliverable));
        Workspace closed = results.CloseSheet();
        Workspace browsing = closed with {
            Run = workspace.Run,
            View = closed.View with { Sheet = new SheetState.Compare(closed.View.Sheet.Seen, Some(shot.Id)) },
        };
        Assert.True(browsing.ShowsSheet);
        Assert.False(browsing.ShowsResults);
        Workspace returned = browsing.CloseSheet() with { Run = run };
        Assert.False(returned.ShowsSheet);
        Assert.True((returned with { Run = run with { Work = Some(Studio.Run((shot, new JobState.Finished(end), 1))) } }).ShowsResults);
    }

    [Fact]
    public async Task LeavingALookPreviewRestoresTheDocumentGradeInLookAndKeepsTheViewOverrideForDelivery() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = EffectSamples.Entry(Posterize.Default);
        EffectChain document = EffectCatalog.Standard.Initial;
        Look.Stack hover = new(Guid.NewGuid(), "Chalk", LookPlace.Document, document.Applied(new EffectEdit.Insert(film with { Mix = 0.75f })).ThrowIfFail());
        Look.Stack look = new(Guid.NewGuid(), "Ink", LookPlace.Document, document.Applied(new EffectEdit.Insert(film with { Mix = 0.25f })).ThrowIfFail());
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Look = Some(look.Id) };
        Workspace workspace = Studio.Room(doc) with {
            Stack = document,
            Looks = new([.. StandardLooks.All, look, hover], hasStudioFolder: false),
            Queue = new ViewList([view], OutputCapture.Default),
            View = new WorkspaceView { Entry = Some(view.Id), Plain = true, Preview = Some<PicturePreview>(new PicturePreview.Chain(hover.Effects)) },
        };
        SessionView session = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false);
        Workspace released = workspace with { View = workspace.View with { Plain = false } };
        Workspace left = released with { View = released.View with { Preview = None } };

        Assert.IsType<PictureKind.Plain>(workspace.Shown(session));
        Assert.Empty(workspace.EffectiveStack.Effects);
        Assert.Equal(hover.Effects.Effects, Assert.IsType<PictureKind.Graded>(released.Shown(session)).Stack.Effects);
        Assert.Equal(document.Effects, Assert.IsType<PictureKind.Graded>(left.Shown(session)).Stack.Effects);
        Assert.Equal(look.Effects.Effects, Assert.IsType<PictureKind.Graded>(released.Shown(session with { Tool = PanelInterface.Views })).Stack.Effects);
        Assert.Equal(look.Effects.Effects, workspace.ViewStack.ThrowIfFail().Effects);
        Assert.Equal(document.Effects, (left with { View = left.View with { Entry = None } }).ViewStack.ThrowIfFail().Effects);
    }

    [Fact]
    public async Task EscapeClosesEditorsToolSheetAndFilmsRevealsTheHiddenPanelAndLeavesTheRunGoing() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Workspace workspace = Studio.Room(doc);
        Guid first = Assert.Single(workspace.Stack.Effects.OfType<Effect<ImageFormation>>()).Id;
        Guid last = Assert.Single(workspace.Stack.Effects.OfType<Effect<OutputDither>>()).Id;
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        FilePath file = FilePath.From(await fixtures.PathAsync("Garden.exr")).ThrowIfFail();
        WorkspaceView view = new() {
            Open = [first, last],
            OutputProof = Some<OutputProof>(new OutputProof.Planned(file, new FileIdentity.Companion(new OutputExport.StMap(), None, None))),
            Naming = Some(LookDraft.Of("Mist", LookPlace.Document, workspace.Stack)),
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks()))),
            Sheet = new SheetState.Compare(None),
        };
        Workspace running = workspace with {
            Queue = workspace.Queue.Added(shot),
            Run = workspace.Run with { Work = Some(Studio.Run((shot, Studio.Rendering, 0))) },
        };
        Atom<WorkspaceView> current = Atom(view);
        Atom<bool> hidden = Atom(value: true);
        Stage stage = new(SKRect.Create(1280, 800), 1f);
        IO<Unit> reveal = hidden.SwapIO(static _ => false).Map(unit);
        Option<IO<Unit>> Escape(Key page)
            => (running with { View = current.Value }).Cancelled(new SessionView(stage, PanelState.Docked, page, hidden.Value),
                hidden.Value ? Some(reveal) : None, change => current.SwapIO(change).Map(unit));

        _ = await RhinoHost.RunAsync(Assert.Single(Escape(PanelInterface.Picture).ToSeq()));
        Assert.False(hidden.Value);
        Assert.Equal(view, current.Value);
        WorkspaceView unnamed = view with { Naming = None };
        WorkspaceView uninspected = unnamed with { OutputProof = None };
        WorkspaceView sheet = uninspected with { Tool = None };
        WorkspaceView picture = sheet with { Sheet = new SheetState.Closed(running.Run.Work.Map(static work => work.Id)) };
        Key look = PanelInterface.Picture;
        Seq<(Key Page, WorkspaceView View)> expected = [
            (look, unnamed), (PanelInterface.Files, uninspected), (look, sheet),
            (look, picture), (look, picture with { Open = [first] }), (look, picture with { Open = [] }),
        ];
        Seq<WorkspaceView> steps = await RhinoHost.RunAsync(expected.MapM(step =>
            IO.lift(() => Assert.Single(Escape(step.Page).ToSeq())).Flatten().Bind(_ => current.ValueIO)));

        Assert.Equal(expected.Map(static step => step.View), steps);
        Assert.True(Escape(look).IsNone);
    }
}
