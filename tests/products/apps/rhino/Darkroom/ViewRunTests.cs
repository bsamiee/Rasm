using System.Collections.Concurrent;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ViewRunTests(Studio studio, Fixtures fixtures) {
    [Fact]
    public async Task ARunThatOnlyKeepsItsPicturesCountsEachPictureAndPreviewWithoutAnExportFolder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(1024, 768)) };
        ViewList queue = new([view], OutputCapture.Default with { Targets = [] });
        QueueSettings settings = new() { PreviewSide = 256, FreeSpace = long.MaxValue / 2 };
        (QueuePlan plan, long single, long pair, long larger, RenderFindings checkedSpace) = await RhinoHost.RunAsync((
            from views in ViewSet.Of(doc, queue)
            from planned in QueuePlan.Inspect(doc, views, settings)
            from alone in planned.RequiredStorage(views, settings)
            let doubled = views with { Entries = [view, view with { Id = Guid.NewGuid() }] }
            from plannedPair in QueuePlan.Inspect(doc, doubled, settings)
            from twice in plannedPair.RequiredStorage(doubled, settings)
            from wider in planned.RequiredStorage(views, settings with { PreviewSide = 512 })
            from findings in QueueChecks.Find(planned, views, queue.Target, settings)
            select (planned, alone.Kept, twice.Kept, wider.Kept, findings)).OnMainThread);

        Assert.True(Assert.Single(plan.Entries).Job.Output.IsNone);
        Assert.Empty(plan.Checked.Outputs);
        long bytesPerPixel = GradedFrame.BytesPerPixel;
        Assert.Equal((1024 * 768 + 256 * 192) * bytesPerPixel, single);
        Assert.Equal(2 * single, pair);
        Assert.Equal((1024 * 768 + 512 * 384) * bytesPerPixel, larger);
        (FolderPath _, long free, long needed) = Assert.IsType<(FolderPath, long, long)>(
            Expect.FailedReason(checkedSpace.Accepted, RhinoReason.Unwritable).Subject);
        Assert.Equal(settings.FreeSpace + single, needed);
        RunReading reading = new(None, checkedSpace, [view.Id]);
        Assert.Equal((1L, needed - free), Assert.Single(reading.SpaceShortage.ToSeq()));
    }

    [Fact]
    public async Task ADisabledQueueRefusesToStartAndLeavesNoPendingWork() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender off = QueuedRender.Of(new RenderView.Active()) with { Active = false };
        (Fin<Unit> start, RunReading refused) = await RhinoHost.RunAsync((
            from set in ViewList.Of(doc).Write(new Commit<ViewList>("Leave out", queue => queue.Added(off)))
            from result in QueueRun.Act(doc, new RunAct.Start(new QueueTarget.Here())).Try().runFin.As()
            from state in QueueRun.Reading.Read(doc)
            select (result, state)).OnMainThread);

        Expect.FailedReason(start, FinishingReason.NoActiveEntries);
        Assert.True(refused.Work.IsNone);
    }

    [Fact]
    public async Task RenderingOneViewKeepsItWithoutStartingARunOrWritingToTheDeliveryFolder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints([
            QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(96, 64)) },
        ])));
        OutputCapture capture = OutputCapture.Default with {
            Folder = new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()),
            Stem = new Stem.Literal(NamePart.Create("Draft")),
        };
        (Guid sphere, RunReading preview, Option<DocumentStamp> stamp) = await RhinoHost.RunAsync((
            from disabled in Studio.DisableAutoSave
            from added in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from set in ViewList.Of(doc).Write(new Commit<ViewList>("Queue draft", _ => new ViewList([entry], capture)))
            from kept in RhinoHost.Observed(
                QueueRun.Reading.Changed(doc).Choose(change => change.After.Kept.ContainsKey(entry.Id) ? Some(change.After) : None),
                QueueRun.Act(doc, new RunAct.RenderView(entry)))
            from written in KeptFrames.Stamp(entry.Id, 0, KeptSize.Print)
            select (added, kept, written)).OnMainThread);

        Assert.True(preview.Work.IsNone);
        Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere));
        Assert.Empty(folder.EnumerateFiles());
    }

    [Fact]
    public async Task AProblemObjectOnlyMarksCamerasFacingItEvenWhenTheActiveCameraFacesAway() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderView.Named seen = new("Facing");
        QueuedRender front = QueuedRender.Of(seen);
        QueuedRender back = QueuedRender.Of(new RenderView.Active());

        Seq<Guid> affected = await RhinoHost.RunAsync(IO.lift(() => {
            RhinoView active = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
            RhinoViewport viewport = active.ActiveViewport;
            _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
            Point3d eye = new(0, -20, 5);
            viewport.SetCameraLocations(Point3d.Origin, eye);
            _ = doc.NamedViews.Add(seen.View, viewport.Id);
            viewport.SetCameraLocations(new Point3d(0, -40, 10), eye);
            return doc.Objects.AddSphere(new Sphere(Point3d.Origin, 2));
        }).Bind(id => QueueChecks.AffectedViews(doc, [back, front], [id])).OnMainThread);

        Assert.Equal(Seq(front.Id), affected);
    }

    [Fact]
    public async Task ViewsSavedToAFolderReopenTheirOwnModelAndDeliverOnlyTheEnabledViewsWithTheirAssignedLooks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        OutputFolder.Absolute output = new(folder);
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float16)], output, new Stem.Literal(NamePart.Create("Pavilion")), Overwrite: false) {
            Naming = [NameField.View, NameField.Look],
        };
        Look.Stack look = new(Guid.NewGuid(), "Evening", LookPlace.Document, EffectCatalog.Standard.Initial);
        QueuedRender first = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof"), Look = Some(look.Id) };
        QueuedRender second = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        ViewList views = new([first, QueuedRender.Of(new RenderView.Active()) with { Active = false }, second], capture) { Target = new QueueTarget.JobFile(output) };
        RenderQueue queue = RenderQueue.In(folder);

        (ViewRun run, Seq<QueuePlan.PlannedView> plans, bool containsSphere) = await RhinoHost.RunAsync((
            from sphere in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(look), "Save Evening")
            from submitted in Submitted(doc, queue, views, new QueueSettings())
            from reading in queue.Read(ViewRendering.Program)
            let stored = Assert.Single(ViewRun.Of(reading, ViewRendering.Program))
            from model in IO.lift(queue.Model(stored.Jobs[0].Job.Submission))
            from reopened in new DocumentSource.Read(model).Use(copy =>
                from planned in stored.Jobs.MapM(job => QueuePlan.Inspect(copy, job.Work.Alone, new QueueSettings()))
                select (Plans: planned.Bind(static plan => plan.Entries).Strict(), ContainsSphere: copy.Objects.FindId(sphere) is not null))
            select (stored, reopened.Plans, reopened.ContainsSphere)).OnMainThread);

        Assert.True(containsSphere);
        Assert.All(run.Jobs, static job => Assert.True(job.Work.Delivers));
        Assert.Equal(Seq(first.Id, second.Id), plans.Map(static row => row.Entry.Id));
        Assert.Collection(plans,
            row => Assert.Equal(Seq(NamePart.Create("Roof"), NamePart.Create("Evening")), Assert.Single(row.Job.Output.ToSeq()).Scope),
            row => Assert.Equal(NamePart.Create("Court"), Assert.Single(row.Job.Output.ToSeq()).Scope[0]));
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX))]
    public async Task AStoppedSunStudyGoesOnAtItsFirstMissingMinuteWithoutReplacingTheFirstPicture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderQueue queue = RenderQueue.In(FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail());
        QueuedRender draft = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(64, 48)) };
        (ViewList views, Guid sphere) = await RhinoHost.RunAsync((
            from scene in IO.lift(() => {
                using AnimationProperties animation = doc.AnimationProperties;
                animation.CaptureType = AnimationProperties.CaptureTypes.DaySunStudy;
                RhinoView active = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
                animation.ViewportName = active.ActiveViewport.Name;
                animation.FrameCount = 36;
                (animation.StartYear, animation.EndYear, animation.StartMonth, animation.EndMonth) = (2026, 2026, 6, 6);
                (animation.StartDay, animation.EndDay, animation.StartHour, animation.EndHour) = (21, 21, 12, 12);
                (animation.StartMinutes, animation.EndMinutes, animation.StartSeconds, animation.EndSeconds) = (0, 2, 0, 0);
                animation.MinutesBetweenFrames = 1;
                doc.AnimationProperties = animation;
                return doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
            })
            from added in ViewList.AddedAnimation(doc, AnimationProperties.CaptureTypes.DaySunStudy, draft)
            from held in ViewList.Read(doc)
            from submitted in Submitted(doc, queue, held, new QueueSettings())
            select (held, scene)).OnMainThread);
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints(views.Entries)));
        ConcurrentQueue<QueuedJob> saved = new();
        RenderWorker worker = new(queue, [ViewRendering.Program]) {
            Clock = TimeProvider.System,
            Report = happened => happened is QueueEvent.Saved { Job: var job }
                ? IO.lift(() => saved.Enqueue(job)) >> when(job.Saved is 1, RenderWorker.Control(job.Id, SessionControl.Stop).Map(unit)).As() : unitIO,
        };

        await RhinoHost.RunAsync(Studio.DisableAutoSave >> worker.Run);
        ViewJob stopped = Assert.Single(await JobsAsync());
        Assert.IsType<JobState.Cancelled>(stopped.Job.State);
        KeptGeneration first = Assert.Single(stopped.Committed.Values);
        Assert.Equal(SequenceNumber.MinValue, first.Moment);

        await RhinoHost.RunAsync(Studio.DisableAutoSave >> queue.Resume(stopped.Job.Id).Map(unit) >> worker.Run);
        ViewJob finished = Assert.Single(await JobsAsync());
        Assert.IsType<JobState.Finished>(finished.Job.State);
        Assert.Equal([1, 2, 3], saved.Select(static job => job.Saved));
        Assert.Equal(Some(first), finished.Committed.Find(0));
        (Option<KeptGeneration> replaced, Seq<Option<DocumentStamp>> stamps) = await RhinoHost.RunAsync((
            from previous in KeptFrames.At(entry.Id, 0, previous: true)
            from read in Seq(0, 1, 2).MapM(moment => KeptFrames.Stamp(entry.Id, moment, KeptSize.Print))
            select (previous, read)).OnMainThread);
        Assert.True(replaced.IsNone);
        Assert.All(stamps, stamp => Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere)));

        async Task<Seq<ViewJob>> JobsAsync() => Assert.Single(ViewRun.Of(await RhinoHost.RunAsync(queue.Read(ViewRendering.Program)), ViewRendering.Program)).Jobs;
    }

    [Fact]
    public async Task APictureAPersonChoosesTakesThePlaceOfTheRunsOwnAndTheRunRemembersWhatItDelivered() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        (RhinoDoc doc, _) = await studio.PhotographAsync(shot);
        ViewJob job = Assert.Single(Studio.Run((shot, new JobState.Finished(Instant.FromUnixTimeSeconds(60)), 1)).Jobs);

        (KeptGeneration earlier, KeptGeneration rendered, KeptGeneration restored, HashMap<int, KeptGeneration> chosen, Option<KeptGeneration> newest) = await RhinoHost.RunAsync((
            from old in KeptFrames.At(shot.Id, 0).Map(static found => Assert.Single(found.ToSeq()))
            from found in KeptFrames.Find(doc, old, KeptSize.Print)
            from print in use(IO.lift(found.ToFin(Error.New("No earlier picture"))))
            from again in KeptFrames.Save(shot.Id, SequenceNumber.MinValue, print, 32)
            from back in KeptFrames.Restore(old)
            from kept in KeptFrames.Choose(job.Job.Id, back)
            from read in KeptFrames.Chosen(job.Job.Id, shot.Id)
            from last in KeptFrames.At(shot.Id, 0)
            select (old, again, back, read, last)).OnMainThread);
        RunReading run = new(Some(new ViewRun(job.Work.Run, [job with { Frames = [(0, rendered)] }])), new RenderFindings([]), []);

        Assert.Equal(Some(restored), newest);
        Assert.Equal(earlier.Written, restored.Written);
        Assert.Equal(Some(rendered), run.Generation(shot.Id, 0));
        Assert.Equal(Some(restored), (run with { Chosen = [(shot.Id, chosen)] }).Generation(shot.Id, 0));
    }

    // --- [FIXTURES]

    private static IO<Unit> Submitted(RhinoDoc doc, RenderQueue queue, ViewList views, QueueSettings settings)
        => from set in ViewSet.Of(doc, views)
           from plan in QueuePlan.Inspect(doc, set, settings)
           let run = Guid.CreateVersion7()
           from submitted in ViewRendering.Submit(doc, queue, plan.Entries.Map(row => (row.Work(run, set), 1d)).Strict(), views.Priority, None)
           select unit;
}
