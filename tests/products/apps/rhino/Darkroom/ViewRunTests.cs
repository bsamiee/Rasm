using System.Collections.Concurrent;
using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Imaging;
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
    public async Task ARunThatOnlyKeepsItsPicturesCountsEachPictureAndPreviewWithoutAnExportFolder() {
        QueuedRender view = Studio.Shot("Hall") with { Size = new RenderSize(new Size(1024, 768)) };
        ViewList queue = new([view], OutputCapture.Default with { Targets = [] });
        QueueSettings settings = new() { PreviewSide = 256, FreeSpace = long.MaxValue / 2 };

        (QueuePlan plan, long single, long pair, long larger, Seq<RenderFinding> found) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from views in ViewSet.Of(doc, queue)
            from planned in QueuePlan.Inspect(doc, views, settings)
            from alone in planned.RequiredStorage(views, settings)
            let doubled = views with { Entries = [view, view with { Id = Guid.NewGuid() }] }
            from both in QueuePlan.Inspect(doc, doubled, settings)
            from twice in both.RequiredStorage(doubled, settings)
            from wider in planned.RequiredStorage(views, settings with { PreviewSide = 512 })
            from findings in QueueChecks.Find(planned, views, queue.Target, settings)
            select (planned, alone.Kept, twice.Kept, wider.Kept, findings));

        Assert.True(Assert.Single(plan.Entries).Job.Output.IsNone);
        Assert.Empty(plan.Checked.Outputs);
        long bytes = GradedFrame.BytesPerPixel;
        Assert.Equal((1024 * 768 + 256 * 192) * bytes, single);
        Assert.Equal(2 * single, pair);
        Assert.Equal((1024 * 768 + 512 * 384) * bytes, larger);
        (_, long free, long needed) = Assert.IsType<(FolderPath, long, long)>(Expect.FailedReason(RenderFinding.Accepted(found), RhinoReason.Unwritable).Subject);
        Assert.Equal(settings.FreeSpace + single, needed);
        Assert.Equal((1L, needed - free), Assert.Single(new RunReading(None, found, [view.Id]).SpaceShortage.ToSeq()));
    }

    [Fact]
    public async Task AMissingTextureHoldsBackOnlyTheViewThatSeesIt() {
        string absent = await fixtures.PathAsync("Stone.png");
        RenderView facing = RenderView.Named("Facing");

        Seq<RenderFinding> found = await RhinoHost.InDocumentAsync(fixtures, doc =>
            IO.lift(() => {
                using Material stone = new();
                using Texture picture = new() { FileName = absent };
                Assert.True(stone.SetTexture(picture, TextureType.Bitmap));
                using ObjectAttributes clad = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, MaterialIndex = doc.Materials.Add(stone) };
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 2), clad);
                RhinoViewport viewport = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewport;
                Point3d eye = new(0, -20, 5);
                _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
                viewport.SetCameraLocations(Point3d.Origin, eye);
                _ = doc.NamedViews.Add(facing.Name, viewport.Id);
                viewport.SetCameraLocations(new Point3d(0, -40, 10), eye);
            }) >> QueueChecks.Preflight(doc, ViewList.Empty.Added(QueuedRender.Of(RenderView.Active), QueuedRender.Of(facing))));

        RenderFinding missing = Assert.Single(found, finding => finding.Asset.Exists(path => string.Equals(Path.GetFileName(path), Path.GetFileName(absent), StringComparison.Ordinal)));
        Assert.Equal((true, Seq(1)), (missing.Refuses, missing.Jobs));
    }

    [Fact]
    public async Task ConflictingOverwriteNamesRefuseTheBatchEvenWithAnUnrelatedReadyView() {
        (RhinoDoc doc, _) = await studio.ModelAsync();
        (_, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png);
        ViewList views = new([Studio.Shot("Roof"), Studio.Shot("roof"), Studio.Shot("Court")], capture with { Delivers = true, Overwrite = true });

        Seq<RenderFinding> found = await RhinoHost.RunOnMainThreadAsync(QueueChecks.Preflight(doc, views));
        Seq<RenderFinding> conflicts = QueueChecks.Global(found).Filter(static finding => StorageReason.Taken.IsCauseOf(finding.Reason));

        Assert.Equal([0, 1], QueueChecks.Refused(conflicts).Order());
        Expect.FailedReason(RenderFinding.Accepted(conflicts), StorageReason.Taken);
    }

    [Fact]
    public async Task ADisabledQueueRefusesToStartAndLeavesNoPendingWork() {
        (Fin<Unit> start, RunReading refused) = await RhinoHost.InDocumentAsync(fixtures, static doc =>
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("Leave out", static queue => queue.Added(Studio.Shot("Off") with { Active = false })))
            from result in QueueRun.Start(doc, new QueueTarget.Here()).Try().runFin.As()
            from state in QueueRun.Reading.Read(doc)
            select (result, state));

        Expect.FailedReason(start, FinishingReason.NoActiveEntries);
        Assert.True(refused.Work.IsNone);
    }

    // --- [RUNS]

    [Fact]
    public async Task AQueuedColorTableUsesTheFrozenGradeWhenTheDocumentHasAnother() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectChain bright = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f)))).ThrowIfFail();
        ViewWork work = new(Guid.CreateVersion7(), Studio.Shot("Roof"), ViewWork.Effects.Encode(bright).ThrowIfFail(),
            OutputCapture.Default with { Delivers = true, ExportLut = true, ExportStMap = true });

        ViewWork ungraded = work with { Grade = None };
        ViewFrames kept = ViewFrames.Empty with { Grade = work.Grade };
        (DeliveryRequest frozen, DeliveryRequest current) = await RhinoHost.RunAsync((
            from queued in DeliveryRequest.Table(doc, work)
            from live in DeliveryRequest.Table(doc, ungraded)
            select (queued, live)).OnMainThread);

        Assert.Equal(work, ungraded.Frozen(kept));
        Assert.Equal(work, work.Frozen(kept with { Grade = ViewWork.Effects.Encode(EffectChain.Empty).ThrowIfFail() }));
        Assert.Equal(work.Grade, new ViewRun(work.Run, Seq(ungraded with { Entry = Studio.Shot("Hall") }, work).Map(static view =>
            new ViewJob(ViewRendering.Program.Job(view.Entry.Label, view.Entry.Frames, view).ThrowIfFail(), view, ViewFrames.Empty)).Strict()).Grade);
        Assert.Equal(bright.Effects, frozen.Stack.Effects);
        Assert.Equal(EffectCatalog.Standard.Initial.Effects, current.Stack.Effects);
        Assert.Empty(frozen.Capture.Targets);
        Assert.False(frozen.Capture.ExportStMap);
        Assert.True(frozen.Capture.ExportLut);
    }

    [Fact]
    public async Task RenderingOneViewKeepsItWithoutStartingARunOrWritingToTheDeliveryFolder() {
        (RhinoDoc doc, Guid sphere) = await studio.ModelAsync();
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png);
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints(Studio.Shot("Draft") with { Size = new RenderSize(Studio.Print.Size) })));

        (RunReading run, Option<DocumentStamp> stamp) = await RhinoHost.RunAsync((
            from disabled in Studio.DisableAutoSave
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("Queue draft", _ => new ViewList([entry], capture)))
            from rendered in RhinoHost.Observed(
                QueueRun.Reading.Changed(doc).Choose(change => change.After.Kept.Find(entry.Id).Map(kept => (Run: change.After, Kept: kept))),
                RenderPreview.Render(doc, entry))
            from print in Studio.Opened(doc, rendered.Kept)
            select (rendered.Run, print.Stamp)).OnMainThread);

        Assert.True(run.Work.IsNone);
        Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder.To()));
    }

    [Fact]
    public async Task AnUnattendedJobReopensItsOwnModelAndDeliversOnlyTheEnabledViewsWithTheirAssignedLooks() {
        (RhinoDoc doc, Guid sphere) = await studio.ModelAsync();
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png);
        EffectChain bright = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(EffectSamples.Entry(new SceneExposure(1f)))).ThrowIfFail();
        Look.Stack look = new(Guid.NewGuid(), "Evening", RenderSettingsSource.Stored, bright);
        ViewList views = new([Studio.Shot("Roof") with { Look = Some(look.Id) }, Studio.Shot("Off") with { Active = false }, Studio.Shot("Court")],
            capture with { Naming = [NameField.View, NameField.Look] });
        RenderQueue queue = RenderQueue.In(folder);

        (bool delivers, Seq<(Seq<NamePart> Scope, Seq<Effect> Films)> plans) = await RhinoHost.RunAsync((
            from saved in LookLibrary.Save(doc, look)
            from listed in ViewList.Of(doc).Write(new Commit<ViewList>("List the views", _ => views))
            from sent in QueueRun.Start(doc, new QueueTarget.JobFile(capture.Folder))
            from removed in Calls.Accepted(() => doc.Objects.Delete(sphere, quiet: true))
            from later in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from queued in queue.Read(ViewRendering.Program)
            let jobs = Assert.Single(ViewRun.Of(queued)).Jobs
            from model in IO.lift(queue.Model(jobs[0].Job.Submission))
            from reopened in new DocumentSource.Read(model).Use(copy =>
                from snapshot in IO.lift(() => {
                    Assert.NotEqual(Guid.Empty, later);
                    Assert.NotEqual(doc.RuntimeSerialNumber, copy.RuntimeSerialNumber);
                    Assert.NotNull(copy.Objects.FindId(sphere));
                    Assert.Null(copy.Objects.FindId(later));
                })
                from planned in jobs.MapM(job => QueuePlan.Inspect(copy, job.Work.Alone, new QueueSettings()))
                select planned.Bind(static plan => plan.Entries).Strict())
            select (jobs.ForAll(static job => job.Work.Output.Delivers), reopened.Map(static view => (Assert.Single(view.Job.Output.ToSeq()).Scope, view.Grade.Effects)).Strict())).OnMainThread);

        Assert.True(delivers);
        Assert.Equal(Seq((Seq(NamePart.Create("Roof"), NamePart.Create("Evening")), bright.Effects), (Seq(NamePart.Create("Court")), EffectCatalog.Standard.Initial.Effects)), plans);
    }

    [Fact]
    public async Task AStoppedSunStudyReopensAtTheFirstMissingMinuteWithoutReplacingItsFirstPrint() {
        (RhinoDoc doc, Guid sphere) = await studio.ModelAsync();
        (FolderPath folder, OutputCapture capture) = await studio.PlacedAsync(OutputTarget.Png);
        QueuedRender draft = Assert.Single(await fixtures.TakeAsync(Studio.Prints(Studio.Shot("Noon") with { Size = new RenderSize(new Size(64, 48)) })));
        RenderQueue queue = RenderQueue.In(folder);
        ConcurrentQueue<QueuedJob> saved = new();
        RenderWorker worker = new(queue, [ViewRendering.Program]) {
            Clock = TimeProvider.System,
            Open = _ => new DocumentSource.Live(doc),
            Report = happened => happened is QueueEvent.Saved { Job: var job }
                ? IO.lift(() => saved.Enqueue(job)) >> when(job.Saved is 1, RenderWorker.Control(job.Id, SessionControl.Stop).Map(unit)).As() : unitIO,
        };
        await RhinoHost.RunAsync((
            from configured in IO.lift(() => {
                using AnimationProperties animation = doc.AnimationProperties;
                animation.CaptureType = AnimationProperties.CaptureTypes.DaySunStudy;
                animation.ViewportName = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewport.Name;
                animation.FrameCount = 36;
                (animation.StartYear, animation.EndYear, animation.StartMonth, animation.EndMonth) = (2026, 2026, 6, 6);
                (animation.StartDay, animation.EndDay, animation.StartHour, animation.EndHour) = (21, 21, 12, 12);
                (animation.StartMinutes, animation.EndMinutes, animation.StartSeconds, animation.EndSeconds) = (0, 2, 0, 0);
                animation.MinutesBetweenFrames = 1;
                doc.AnimationProperties = animation;
            })
            from listed in ViewList.AddedAnimation(doc, AnimationProperties.CaptureTypes.DaySunStudy, draft)
            from placed in ViewList.Of(doc).Write(new Commit<ViewList>("Place the files", views => views with { Output = capture }))
            from sent in QueueRun.Start(doc, new QueueTarget.JobFile(capture.Folder))
            select sent).OnMainThread);

        ViewJob stopped = await WorkedAsync(unitIO);
        Assert.IsType<JobState.Cancelled>(stopped.Job.State);
        string model = queue.Model(stopped.Job.Submission).ThrowIfFail().To();
        Assert.True(File.Exists(model));

        ViewJob finished = await WorkedAsync(queue.Resume(stopped.Job.Id).Bind(static resumed => IO.lift(() => Assert.True(resumed))));

        Assert.IsType<JobState.Finished>(finished.Job.State);
        Assert.Equal((stopped.Job.Id, stopped.Job.Submission), (finished.Job.Id, finished.Job.Submission));
        Assert.Equal(Assert.Single(stopped.Job.Rendered), finished.Job.Rendered[0]);
        Assert.False(File.Exists(model));
        Assert.Equal([1, 2, 3], saved.Select(static job => job.Saved));
        (Seq<KeptGeneration> kept, Seq<Option<DocumentStamp>> stamps) = await RhinoHost.RunAsync((
            from index in KeptFrames.Index(draft.Id)
            from read in index.MapM(print => Studio.Opened(doc, print).Map(static opened => opened.Stamp))
            select (index, read)).OnMainThread);
        Assert.Equal(Seq(0, 1, 2), kept.Map(static print => print.Moment.To()));
        Assert.Equal(Assert.Single(toSeq(stopped.Committed.Values)), kept[0]);
        Assert.All(stamps, stamp => Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere)));
        Assert.Equal(3, Directory.EnumerateFiles(folder.To(), "*.png", SearchOption.AllDirectories).Count());

        AnimationSeries series = Assert.Single(finished.Entry.Series.ToSeq());
        FrameSequence prior = await RhinoHost.RunAsync(KeptFrames.Shot(series, [kept[0]]));
        FrameSequence resumed = await RhinoHost.RunAsync(KeptFrames.Shot(prior, kept.Tail));
        Assert.Equal((series.Rate, Some(series.Count)), (resumed.Rate, resumed.Frames));
        Assert.Equal([0, 1, 2], resumed.Archives.Keys.Order());
        Assert.Equal(prior.Archives[0], resumed.Archives[0]);

        async Task<ViewJob> WorkedAsync(IO<Unit> before) {
            Seq<QueuedJob> jobs = await RhinoHost.RunAsync(Studio.DisableAutoSave >> before >> worker.Run >> queue.Read(ViewRendering.Program));
            return Assert.Single(Assert.Single(ViewRun.Of(jobs)).Jobs);
        }
    }
}
