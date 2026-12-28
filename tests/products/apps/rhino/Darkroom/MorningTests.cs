using Darkroom.Filmstrips;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Output.Proofs;
using Darkroom.Output;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MorningTests(Fixtures fixtures) {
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
    public async Task MorningRejectsAStalePrintByShotIdentityEvenAfterTheQueueChangesOrder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender court = QueuedRender.Of(new RenderView.Named("Court"));
        QueuedRender pool = QueuedRender.Of(new RenderView.Named("Pool"));
        QueuedRender missing = QueuedRender.Of(new RenderView.Named("Lobby"));
        Instant end = Instant.FromUtc(2026, 12, 17, 4, 30);
        TakeProgress saved = new(gate.Id, [new ShotReceipt(None, None)]) { FinishedAt = Some(end) };
        TakeProgress retried = saved with { Take = pool.Id, Attempts = 2, PriorFailure = Some("Renderer busy") };
        TakeProgress failed = new(roof.Id) { PriorFailure = Some("Missing texture"), SkippedAt = Some(end) };
        QueueProgress checkpoint = new(end - NodaTime.Duration.FromHours(4), new BatchProgress([
            saved, failed, saved with { Take = court.Id }, retried, saved with { Take = missing.Id },
        ]));
        Workspace workspace = Studio.Room(doc);
        WorkItem<QueueJob, QueueProgress> night = Studio.Work(WorkStatus.Completed, [gate, roof, court, pool, missing], Some(checkpoint));
        RunReading morning = new(Some(night), Alive: false, None, new RenderFindings([]), [pool.Id, court.Id, gate.Id, missing.Id, roof.Id]) {
            Kept = toHashMap(Seq(gate, roof, court, pool).Map(shot =>
                (shot.Id, new KeptGeneration(shot.Id, SequenceNumber.MinValue, 1L, end.ToDateTimeUtc())))),
        };
        Workspace reordered = workspace with {
            Run = morning,
            Queue = new RenderQueue([pool, court, gate, missing, roof], OutputCapture.Default),
            View = new WorkspaceView { LeftOut = [court.Id] },
        };

        Assert.Equal(Some(failed), morning.TakeOf(roof.Id));
        Assert.Equal(Some(retried), morning.TakeOf(pool.Id));
        Assert.True(morning.TakeOf(Guid.NewGuid()).IsNone);
        Assert.Equal(Seq(pool, gate), reordered.ShutWall().Deliverable);
        RunReading refreshed = workspace.Run with { Work = Some(night), Kept = morning.Kept };
        Assert.Equal(Seq(pool, gate), (reordered with { Run = refreshed }).ShutWall().Deliverable);
    }

    [Fact]
    public async Task OnlyANewFinishedNightReopensMorningAndFailedPrintsRemainVisible() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        WorkItem<QueueJob, QueueProgress> work = Studio.Work(WorkStatus.Completed, [shot]);
        Workspace workspace = Studio.Room(doc);
        KeptGeneration print = new(shot.Id, SequenceNumber.MinValue, 1L, DateTime.UnixEpoch);
        RunReading run = workspace.Run with { Work = Some(work), Kept = [(shot.Id, print)], RunPrints = [(shot.Id, print)] };
        Workspace morning = workspace with { Run = run, Queue = workspace.Queue.Added(shot) };

        Instant end = Instant.FromUtc(2026, 12, 17, 4, 30);
        TakeProgress skipped = new(shot.Id) { SkippedAt = Some(end), PriorFailure = Some("Out of memory") };
        RunReading failed = new(Some(work with { Checkpoint = Some(new QueueProgress(end, new BatchProgress([skipped]))) }),
            Alive: false, None, new RenderFindings([]), [shot.Id]) { Kept = run.Kept };
        Workspace empty = morning with { Run = failed };
        Assert.True(empty.MorningWall);
        Assert.Equal(shot, Assert.Single(Assert.Single(QueueSession.WallEntries.Member.Read(empty).ToSeq())));
        Assert.Empty(empty.Deliverable);
        Assert.False((morning with { Run = run with { Work = Some(work with { Status = WorkStatus.Cancelled }) } }).Walled);
        Assert.True(morning.MorningWall);
        Assert.Equal(shot, Assert.Single(morning.Deliverable));
        Workspace closed = morning.ShutWall();
        Workspace browsing = closed with {
            Run = workspace.Run,
            View = closed.View with { Wall = new WallState.Every(closed.View.Wall.Seen, Some(shot.Id)) },
        };
        Assert.True(browsing.Walled);
        Assert.False(browsing.MorningWall);
        Workspace returned = browsing.ShutWall() with { Run = run };
        Assert.False(returned.Walled);
        Assert.True((returned with { Run = run with { Work = Some(work with { Id = WorkId.Create(Guid.NewGuid()) }) } }).MorningWall);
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
            Looks = LookLibrary.Validated([.. StandardLooks.All, look, hover], hasStudioFolder: false).ThrowIfFail(),
            Queue = new RenderQueue([view], OutputCapture.Default),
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
    public async Task EscapeClosesEditorsToolWallAndFilmsRevealsTheHiddenPanelAndLeavesTheNightRunning() {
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
            Wall = new WallState.Every(None),
        };
        Workspace running = workspace with {
            Queue = workspace.Queue.Added(shot),
            Run = workspace.Run with { Work = Some(Studio.Work(WorkStatus.Leased, [shot])), Alive = true },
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
        WorkspaceView wall = uninspected with { Tool = None };
        WorkspaceView picture = wall with { Wall = new WallState.Closed(running.Run.Work.Map(static work => work.Id)) };
        Key look = PanelInterface.Picture;
        Seq<(Key Page, WorkspaceView View)> expected = [
            (look, unnamed), (PanelInterface.Files, uninspected), (look, wall),
            (look, picture), (look, picture with { Open = [first] }), (look, picture with { Open = [] }),
        ];
        Seq<WorkspaceView> steps = await RhinoHost.RunAsync(expected.MapM(step =>
            IO.lift(() => Assert.Single(Escape(step.Page).ToSeq())).Flatten().Bind(_ => current.ValueIO)));

        Assert.Equal(expected.Map(static step => step.View), steps);
        Assert.True(Escape(look).IsNone);
    }
}
