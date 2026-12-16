using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

public sealed class MorningTests(Fixtures fixtures) {
    [Fact]
    public async Task APreviousPrintCannotStandInForAFailedViewAfterTheQueueHasBeenReordered() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender court = QueuedRender.Of(new RenderView.Named("Court"));
        QueuedRender pool = QueuedRender.Of(new RenderView.Named("Pool"));
        QueueJob job = new(None, 1, [gate, roof, court, pool], OutputCapture.Default, 9);
        Instant end = Instant.FromUtc(2026, 12, 17, 4, 30);
        TakeProgress saved = new(Some(SequenceNumber.MinValue), [None], None) { FinishedAt = Some(end) };
        TakeProgress failed = new(None, [], None) { Skipped = Some("Missing texture"), SkippedAt = Some(end) };
        QueueProgress checkpoint = new(end - NodaTime.Duration.FromHours(4), new BatchProgress([saved, failed, saved, saved]));
        WorkItem<QueueJob, QueueProgress> work = new(
            WorkId.Create(Guid.NewGuid()), job.Partition.ThrowIfFail(), WorkStatus.Completed, job, Some(checkpoint),
            None, None, 1, 3, 0, checkpoint.Started, end, None);
        RunReading morning = new(Some(work), false, None, new RenderFindings([])) {
            Planned = [pool.Id, court.Id, gate.Id, roof.Id],
            Kept = [gate.Id, roof.Id, court.Id, pool.Id],
        };
        DarkroomState room = new(doc, EffectChain.Empty, None, LookLibrary.Empty, new RenderQueue([pool, court, gate, roof], job.Output),
            morning, DeliveryReading.Idle, new PictureReading(None), new DarkroomView { LeftOut = [court.Id] });

        Assert.Equal(Some("Missing texture"), morning.TakeOf(roof.Id).Bind(static take => take.Skipped));
        Assert.Equal(Seq(pool, gate), room.ShutWall.Deliverable);
    }

    [Fact]
    public async Task BrowsingEveryViewBetweenRunsKeepsMorningClosedOnlyForTheAcknowledgedNight() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        QueueJob job = new(None, 1, [entry], OutputCapture.Default, 9);
        Instant end = Instant.FromUtc(2026, 12, 17, 7, 0);
        WorkItem<QueueJob, QueueProgress> work = new(
            WorkId.Create(Guid.NewGuid()), job.Partition.ThrowIfFail(), WorkStatus.Completed, job, None, None, None, 1, 3, 0, end, end, None);
        RunReading run = new(Some(work), false, None, new RenderFindings([])) { Kept = [entry.Id] };
        DarkroomState morning = new(doc, EffectChain.Empty, None, LookLibrary.Empty, new RenderQueue(job.Entries, job.Output),
            run, DeliveryReading.Idle, new PictureReading(None), new DarkroomView());
        DarkroomState closed = morning.ShutWall;
        DarkroomState browsing = closed with {
            Run = run with { Work = None },
            View = closed.View with { Wall = new WallState.Every(closed.View.Wall.Seen, Some(entry.Id)) },
        };
        DarkroomState returned = browsing.ShutWall with { Run = run };

        Assert.True(morning.MorningWall);
        Assert.False(returned.Walled);
        Assert.True((returned with { Run = run with { Work = Some(work with { Id = WorkId.Create(Guid.NewGuid()) }) } }).MorningWall);
    }

    [Fact]
    public async Task ReleasingPlainAndLeavingAHoverRestoresTheViewsOwnGradeWithoutChangingTheDocument() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Effect effect = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Posterize>>()).First;
        EffectChain document = EffectCatalog.Standard.Initial;
        EffectChain hover = document.Applied(new EffectEdit.Insert(effect with { Mix = 0.75f })).ThrowIfFail();
        Look.Stack look = new(Guid.NewGuid(), "Ink", LookPlace.Document, document.Applied(new EffectEdit.Insert(effect with { Mix = 0.25f })).ThrowIfFail());
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Look = Some(look.Id) };
        DarkroomState held = new(doc, document, None, LookLibrary.Validated([.. StandardLooks.All, look], hasStudioFolder: false).ThrowIfFail(),
            new RenderQueue([view], OutputCapture.Default), new RunReading(None, false, None, new RenderFindings([])), DeliveryReading.Idle,
            new PictureReading(None), new DarkroomView { Entry = Some(view.Id), Plain = true, Preview = Some<PicturePreview>(new PicturePreview.Chain(hover)) });
        DarkroomState released = held with { View = held.View with { Plain = false } };
        DarkroomState left = released with { View = released.View with { Preview = None } };

        Assert.Empty(held.EffectiveStack.Effects);
        Assert.Equal(0.75f, Assert.Single(released.EffectiveStack.Effects.OfType<Effect<Posterize>>()).Mix);
        Assert.Equal(0.25f, Assert.Single(left.EffectiveStack.Effects.OfType<Effect<Posterize>>()).Mix);
        Assert.Equal(document, (left with { View = left.View with { Entry = None } }).EffectiveStack);
    }

    [Fact]
    public async Task EscapeUnwindsInspectionNamingAndToolsBeforeRevealingHiddenControlsAndClosingFilms() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Guid first = Guid.NewGuid();
        Guid last = Guid.NewGuid();
        DarkroomView view = new() {
            Open = [first, last],
            Inspecting = Some(FilePath.From(Path.GetFullPath("Garden.exr")).ThrowIfFail()),
            Naming = Some(new LookDraft("Mist", LookPlace.Document)),
            Tool = Some<PictureTool>(new PictureTool.Stops()),
        };
        QueueJob job = new(None, 1, [QueuedRender.Of(new RenderView.Active())], OutputCapture.Default, 9);
        WorkItem<QueueJob, QueueProgress> running = new(
            WorkId.Create(Guid.NewGuid()), job.Partition.ThrowIfFail(), WorkStatus.Leased, job, None, None, None, 1, 3, 0, default, default, None);
        DarkroomState room = new(doc, EffectChain.Empty, None, LookLibrary.Empty, new RenderQueue(job.Entries, job.Output),
            new RunReading(Some(running), true, None, new RenderFindings([])), DeliveryReading.Idle, new PictureReading(None), view);
        Atom<DarkroomView> current = Atom(view);
        Atom<bool> hidden = Atom(true);
        IO<Unit> reveal = hidden.SwapIO(static _ => false).Map(unit);
        Option<IO<Unit>> Escape() => (room with { View = current.Value }).Cancelled(
            hidden.Value ? Some(reveal) : None, change => current.SwapIO(change).Map(unit));

        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.Equal(view with { Inspecting = None }, current.Value);
        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.Equal(view with { Inspecting = None, Naming = None }, current.Value);
        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.True(current.Value.Tool.IsNone);
        Assert.True(hidden.Value);
        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.False(hidden.Value);
        Assert.Equal(Seq(first, last), current.Value.Open);
        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.Equal(Seq(first), current.Value.Open);
        _ = await RhinoHost.RunAsync(Assert.Single(Escape().ToSeq()));
        Assert.Empty(current.Value.Open);
        Assert.True(Escape().IsNone);
    }
}
