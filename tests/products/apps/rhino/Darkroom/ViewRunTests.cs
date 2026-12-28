using System.Collections.Concurrent;
using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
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

    // --- [CHECKS]

    [Fact]
    public async Task ARunWithoutRoomForItsPicturesAndPreviewsIsRefusedWithTheBytesItLacks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        ViewList queue = ViewList.Empty.Added(
            Studio.Shot("Hall") with { Size = new RenderSize.Fixed(new Size(1024, 768)) },
            Studio.Shot("Stair") with { Size = new RenderSize.Fixed(new Size(512, 384)) });
        QueueSettings settings = new() { PreviewSide = 256, FreeSpace = long.MaxValue / 2 };

        RenderFindings found = await RhinoHost.RunAsync((
            from views in ViewSet.Of(doc, queue)
            from plan in QueuePlan.Inspect(doc, views, settings)
            from findings in QueueChecks.Find(plan, views, queue.Target, settings)
            select findings).OnMainThread);

        (_, long free, long needed) = Assert.IsType<(FolderPath, long, long)>(Expect.FailedReason(found.Accepted, RhinoReason.Unwritable).Subject);
        Assert.Equal(settings.FreeSpace + (1024 * 768 + 512 * 384 + 2 * 256 * 192) * (long)GradedFrame.BytesPerPixel, needed);
        Assert.Equal((2L, needed - free), Assert.Single(new RunReading(None, found, queue.Entries.Map(static entry => entry.Id)).SpaceShortage.ToSeq()));
    }

    [Fact]
    public async Task AMissingTextureHoldsBackOnlyTheViewThatSeesIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string absent = await fixtures.PathAsync("Stone.png");
        RenderView.Named facing = new("Facing");

        RenderFindings found = await RhinoHost.RunAsync((
            from scene in IO.lift(() => {
                using Material stone = new();
                using Texture picture = new() { FileName = absent };
                Assert.True(stone.SetTexture(picture, TextureType.Bitmap));
                using ObjectAttributes clad = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, MaterialIndex = doc.Materials.Add(stone) };
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 2), clad);
                RhinoViewport viewport = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewport;
                Point3d eye = new(0, -20, 5);
                _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
                viewport.SetCameraLocations(Point3d.Origin, eye);
                _ = doc.NamedViews.Add(facing.View, viewport.Id);
                viewport.SetCameraLocations(new Point3d(0, -40, 10), eye);
            })
            from findings in QueueChecks.Preflight(doc, ViewList.Empty.Added(QueuedRender.Of(new RenderView.Active()), QueuedRender.Of(facing)))
            select findings).OnMainThread);

        RenderFinding missing = Assert.Single(found.Found, finding => finding.Asset.Exists(path => string.Equals(Path.GetFileName(path), Path.GetFileName(absent), StringComparison.Ordinal)));
        Assert.Equal((CheckGrade.Refusal, Seq(1)), (missing.Grade, missing.Jobs));
    }

    [Fact]
    public async Task ADisabledQueueRefusesToStartAndLeavesNoPendingWork() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);

        (Fin<Unit> start, RunReading refused) = await RhinoHost.RunAsync((
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("Leave out", static queue => queue.Added(Studio.Shot("Off") with { Active = false })))
            from result in QueueRun.Act(doc, new RunAct.Start(new QueueTarget.Here())).Try().runFin.As()
            from state in QueueRun.Reading.Read(doc)
            select (result, state)).OnMainThread);

        Expect.FailedReason(start, FinishingReason.NoActiveEntries);
        Assert.True(refused.Work.IsNone);
    }

    // --- [RUNS]

    [Fact]
    public async Task RenderingOneViewKeepsItWithoutStartingARunOrWritingToTheDeliveryFolder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Png());
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints(Studio.Shot("Draft") with { Size = new RenderSize.Fixed(new Size(96, 64)) })));

        (Guid sphere, RunReading run, Option<DocumentStamp> stamp) = await RhinoHost.RunAsync((
            from disabled in Studio.DisableAutoSave
            from added in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("Queue draft", _ => new ViewList([entry], capture)))
            from rendered in RhinoHost.Observed(
                QueueRun.Reading.Changed(doc).Choose(change => change.After.Kept.Find(entry.Id).Map(kept => (Run: change.After, Kept: kept))),
                QueueRun.Act(doc, new RunAct.RenderView(entry)))
            from print in Studio.Opened(doc, rendered.Kept)
            select (added, rendered.Run, print.Stamp)).OnMainThread);

        Assert.True(run.Work.IsNone);
        Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder.To()));
    }

    [Fact]
    public async Task ViewsSavedToAFolderReopenWithTheirModelTheirOwnLooksAndTheNamesOfTheirFiles() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Png());
        EffectChain bright = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f)))).ThrowIfFail();
        Look.Stack look = new(Guid.NewGuid(), "Evening", LookPlace.Document, bright);
        ViewList views = new([Studio.Shot("Roof") with { Look = Some(look.Id) }, Studio.Shot("Off") with { Active = false }, Studio.Shot("Court")],
            capture with { Naming = [NameField.View, NameField.Look] });
        RenderQueue queue = RenderQueue.In(folder);

        (bool held, Seq<(Seq<NamePart> Scope, Seq<Effect> Films)> plans) = await RhinoHost.RunAsync((
            from added in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(look), "Save Evening")
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("List the views", _ => views))
            from sent in QueueRun.Act(doc, new RunAct.Start(new QueueTarget.JobFile(capture.Folder)))
            from reading in queue.Read(ViewRendering.Program)
            let jobs = Assert.Single(ViewRun.Of(reading, ViewRendering.Program)).Jobs
            from model in IO.lift(queue.Model(jobs[0].Job.Submission))
            from reopened in new DocumentSource.Read(model).Use(copy =>
                from planned in jobs.MapM(job => QueuePlan.Inspect(copy, job.Work.Alone, new QueueSettings()))
                select (Held: copy.Objects.FindId(added) is not null, Views: planned.Bind(static plan => plan.Entries).Strict()))
            select (reopened.Held, reopened.Views.Map(static view => (Assert.Single(view.Job.Output.ToSeq()).Scope, view.Grade.Effects)).Strict())).OnMainThread);

        Assert.True(held);
        Assert.Equal(Seq((Seq(NamePart.Create("Roof"), NamePart.Create("Evening")), bright.Effects), (Seq(NamePart.Create("Court")), EffectCatalog.Standard.Initial.Effects)), plans);
    }

    [Fact]
    public async Task AStoppedSunStudyGoesOnAtItsFirstMissingMinuteWithoutReplacingTheFirstPicture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(new OutputTarget.Png());
        QueuedRender draft = Assert.Single(await fixtures.TakeAsync(Studio.Prints(Studio.Shot("Noon") with { Size = new RenderSize.Fixed(new Size(64, 48)) })));
        RenderQueue queue = RenderQueue.In(folder);
        ConcurrentQueue<QueuedJob> saved = new();
        RenderWorker worker = new(queue, [ViewRendering.Program]) {
            Clock = TimeProvider.System,
            Open = _ => new DocumentSource.Live(doc),
            Report = happened => happened is QueueEvent.Saved { Job: var job }
                ? IO.lift(() => saved.Enqueue(job)) >> when(job.Saved is 1, RenderWorker.Control(job.Id, SessionControl.Stop).Map(unit)).As() : unitIO,
        };
        Guid sphere = await RhinoHost.RunAsync((
            from added in IO.lift(() => {
                using AnimationProperties animation = doc.AnimationProperties;
                animation.CaptureType = AnimationProperties.CaptureTypes.DaySunStudy;
                animation.ViewportName = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewport.Name;
                animation.FrameCount = 36;
                (animation.StartYear, animation.EndYear, animation.StartMonth, animation.EndMonth) = (2026, 2026, 6, 6);
                (animation.StartDay, animation.EndDay, animation.StartHour, animation.EndHour) = (21, 21, 12, 12);
                (animation.StartMinutes, animation.EndMinutes, animation.StartSeconds, animation.EndSeconds) = (0, 2, 0, 0);
                animation.MinutesBetweenFrames = 1;
                doc.AnimationProperties = animation;
                return doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
            })
            from listed in ViewList.AddedAnimation(doc, AnimationProperties.CaptureTypes.DaySunStudy, draft)
            from placed in ViewList.Of(doc).Write(new Commit<ViewList>("Place the files", views => views with { Output = capture }))
            from sent in QueueRun.Act(doc, new RunAct.Start(new QueueTarget.JobFile(capture.Folder)))
            select added).OnMainThread);

        ViewJob stopped = await WorkedAsync(unitIO);
        ViewJob finished = await WorkedAsync(queue.Resume(stopped.Job.Id).Map(unit));

        Assert.IsType<JobState.Cancelled>(stopped.Job.State);
        Assert.IsType<JobState.Finished>(finished.Job.State);
        Assert.Equal([1, 2, 3], saved.Select(static job => job.Saved));
        (Seq<KeptGeneration> kept, Seq<Option<DocumentStamp>> stamps) = await RhinoHost.RunAsync((
            from index in KeptFrames.Index(draft.Id)
            from read in index.MapM(print => Studio.Opened(doc, print).Map(static opened => opened.Stamp))
            select (index, read)).OnMainThread);
        Assert.Equal(Seq(0, 1, 2), kept.Map(static print => print.Moment.To()));
        Assert.Equal(Assert.Single(stopped.Committed.Values), kept[0]);
        Assert.All(stamps, stamp => Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere)));
        Assert.Equal(3, Directory.EnumerateFiles(folder.To(), "*.png", SearchOption.AllDirectories).Count());

        async Task<ViewJob> WorkedAsync(IO<Unit> before) {
            await RhinoHost.RunAsync(Studio.DisableAutoSave >> before >> worker.Run);
            return Assert.Single(Assert.Single(ViewRun.Of(await RhinoHost.RunAsync(queue.Read(ViewRendering.Program)), ViewRendering.Program)).Jobs);
        }
    }
}
