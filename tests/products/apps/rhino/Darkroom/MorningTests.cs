using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Traversals;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

public sealed class MorningTests(Fixtures fixtures) {
    [Fact]
    public void UncheckingAReadyPrintLeavesItOutWhileRecheckedAndMissingPrintsKeepTheirOwnChoice() {
        QueuedRender pool = QueuedRender.Of(new RenderView.Named("Pool")) with { Active = false };
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        QueuedRender court = QueuedRender.Of(new RenderView.Named("Court"));
        QueuedRender lobby = QueuedRender.Of(new RenderView.Named("Lobby")) with { Active = false };
        DarkroomView view = new() { LeftOut = [court.Id, lobby.Id] };

        DarkroomView kept = view.Kept([pool.Id, gate.Id, court.Id], [pool, gate, court, lobby]);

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
        TakeProgress saved = new(Some(SequenceNumber.MinValue), [None], None) { FinishedAt = Some(end) };
        TakeProgress retried = saved with { Attempts = 2, PriorFailure = Some("Renderer busy") };
        TakeProgress failed = new(None, [], None) { PriorFailure = Some("Missing texture"), SkippedAt = Some(end) };
        QueueProgress checkpoint = new(end - NodaTime.Duration.FromHours(4), new BatchProgress([saved, failed, saved, retried, saved]));
        DarkroomState room = Studio.Room(doc);
        RunReading morning = room.Run with {
            Work = Some(Studio.Work(WorkStatus.Completed, [gate, roof, court, pool, missing], Some(checkpoint))),
            Planned = [pool.Id, court.Id, gate.Id, missing.Id, roof.Id],
            Kept = [gate.Id, roof.Id, court.Id, pool.Id],
        };
        DarkroomState reordered = room with {
            Run = morning,
            Queue = new RenderQueue([pool, court, gate, missing, roof], OutputCapture.Default),
            View = new DarkroomView { LeftOut = [court.Id] },
        };

        Assert.Equal(Some(failed), morning.TakeOf(roof.Id));
        Assert.Equal(Some(retried), morning.TakeOf(pool.Id));
        Assert.True(morning.TakeOf(Guid.NewGuid()).IsNone);
        Assert.Equal(Seq(pool, gate), reordered.ShutWall.Deliverable);
    }

    [Fact]
    public async Task OnlyANewFinishedNightWithKeptPrintsReopensMorningAfterBrowsingEveryView() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        WorkItem<QueueJob, QueueProgress> work = Studio.Work(WorkStatus.Completed, [shot]);
        DarkroomState room = Studio.Room(doc);
        RunReading run = room.Run with { Work = Some(work), Kept = [shot.Id] };
        DarkroomState morning = room with { Run = run, Queue = room.Queue.Added(shot) };

        Assert.False((morning with { Run = run with { Kept = [] } }).Walled);
        Assert.False((morning with { Run = run with { Work = Some(work with { Status = WorkStatus.Cancelled }) } }).Walled);
        Assert.True(morning.MorningWall);
        DarkroomState closed = morning.ShutWall;
        DarkroomState browsing = closed with {
            Run = room.Run,
            View = closed.View with { Wall = new WallState.Every(closed.View.Wall.Seen, Some(shot.Id)) },
        };
        Assert.True(browsing.Walled);
        Assert.False(browsing.MorningWall);
        DarkroomState returned = browsing.ShutWall with { Run = run };
        Assert.False(returned.Walled);
        Assert.True((returned with { Run = run with { Work = Some(work with { Id = WorkId.Create(Guid.NewGuid()) }) } }).MorningWall);
    }

    [Fact]
    public async Task ReleasingPlainThenLeavingALookPreviewRestoresTheViewEvenWhenTheDocumentHasAnotherGrade() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect film = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain document = EffectCatalog.Standard.Initial;
        Look.Stack hover = new(Guid.NewGuid(), "Chalk", LookPlace.Document, document.Applied(new EffectEdit.Insert(film with { Mix = 0.75f })).ThrowIfFail());
        Look.Stack look = new(Guid.NewGuid(), "Ink", LookPlace.Document, document.Applied(new EffectEdit.Insert(film with { Mix = 0.25f })).ThrowIfFail());
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Look = Some(look.Id) };
        DarkroomState room = Studio.Room(doc) with {
            Looks = LookLibrary.Validated([.. StandardLooks.All, look, hover], hasStudioFolder: false).ThrowIfFail(),
            Queue = new RenderQueue([view], OutputCapture.Default),
            View = new DarkroomView { Entry = Some(view.Id), Plain = true, Preview = Some<PicturePreview>(new PicturePreview.Look(hover.Id)) },
        };
        SessionView session = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, DarkroomInterface.Picture, Hidden: false);
        DarkroomState released = room with { View = room.View with { Plain = false } };
        DarkroomState left = released with { View = released.View with { Preview = None } };

        Assert.IsType<PictureKind.Plain>(room.Shown(session));
        Assert.Empty(room.EffectiveStack.Effects);
        Assert.Equal(hover.Effects.Effects, Assert.IsType<PictureKind.Graded>(released.Shown(session)).Stack.Effects);
        Assert.Equal(look.Effects.Effects, left.EffectiveStack.Effects);
        Assert.Equal(document.Effects, (left with { View = left.View with { Entry = None } }).EffectiveStack.Effects);
    }

    [Fact]
    public async Task EscapeUnwindsEditorsThenToolWallBareAndFilmsAndFinallyYieldsDuringANight() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DarkroomState room = Studio.Room(doc);
        Guid first = Assert.Single(room.Stack.Effects.OfType<Effect<ImageFormation>>()).Id;
        Guid last = Assert.Single(room.Stack.Effects.OfType<Effect<OutputDither>>()).Id;
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        DarkroomView view = new() {
            Open = [first, last],
            Inspecting = Some(FilePath.Create(await fixtures.PathAsync("Garden.exr"))),
            Naming = Some(new LookDraft("Mist", LookPlace.Document)),
            Tool = Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks()))),
            Wall = new WallState.Every(None),
        };
        DarkroomState running = room with {
            Queue = room.Queue.Added(shot),
            Run = room.Run with { Work = Some(Studio.Work(WorkStatus.Leased, [shot])), Alive = true },
        };
        Atom<DarkroomView> current = Atom(view);
        Atom<bool> hidden = Atom(value: true);
        Stage stage = new(SKRect.Create(1280, 800), 1f);
        IO<Unit> reveal = hidden.SwapIO(static _ => false).Map(unit);
        Option<IO<Unit>> Escape()
            => (running with { View = current.Value }).Cancelled(new SessionView(stage, PanelState.Docked, DarkroomInterface.Picture, hidden.Value),
                hidden.Value ? Some(reveal) : None, change => current.SwapIO(change).Map(unit));

        Seq<(DarkroomView View, bool Hidden)> steps = await RhinoHost.RunAsync(toSeq(Enumerable.Range(0, 7)).MapM(_ =>
            from action in IO.lift(() => Assert.Single(Escape().ToSeq()))
            from applied in action
            select (current.Value, hidden.Value)));

        DarkroomView unnamed = view with { Naming = None };
        DarkroomView uninspected = unnamed with { Inspecting = None };
        DarkroomView wall = uninspected with { Tool = None };
        DarkroomView bare = wall with { Wall = new WallState.Closed(running.Run.Work.Map(static work => work.Id)) };
        Assert.Equal(Seq((unnamed, true), (uninspected, true), (wall, true), (bare, true), (bare, false),
            (bare with { Open = [first] }, false), (bare with { Open = [] }, false)), steps);
        Assert.True(Escape().IsNone);
    }
}
