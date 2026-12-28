using System.Collections.Concurrent;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Output;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Skia.Editing;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class NightTests(Fixtures fixtures) {
    [Fact]
    public async Task AKeepOnlyNightCountsEachPrintAndProxyEvenWhenThereIsNoExportFolder() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(1024, 768)) };
        RenderQueue queue = new([view], OutputCapture.Default with { Targets = [] });
        QueueSettings settings = new() { KeptSide = 256, DiskReserve = long.MaxValue / 2 };
        (QueuePlan night, long single, long pair, long larger, RenderFindings checkedSpace) = await RhinoHost.RunAsync((
            from job in QueueJob.Of(doc, queue)
            from planned in QueuePlan.Inspect(doc, job, settings)
            from alone in planned.RequiredStorage(job, settings)
            let doubled = job with { Entries = [view, view with { Id = Guid.NewGuid() }] }
            from plannedPair in QueuePlan.Inspect(doc, doubled, settings)
            from twice in plannedPair.RequiredStorage(doubled, settings)
            from wider in planned.RequiredStorage(job, settings with { KeptSide = 512 })
            from findings in QueueChecks.Find(planned, job, queue.Target, settings)
            select (planned, alone.Kept, twice.Kept, wider.Kept, findings)).OnMainThread);

        Assert.True(Assert.Single(night.Batch.Takes).Output.IsNone);
        Assert.Empty(night.Checked.Outputs);
        long bytesPerPixel = GradedFrame.KeptPixelBytes;
        Assert.Equal((1024 * 768 + 256 * 192) * bytesPerPixel, single);
        Assert.Equal(2 * single, pair);
        Assert.Equal((1024 * 768 + 512 * 384) * bytesPerPixel, larger);
        (FolderPath _, long free, long needed) = Assert.IsType<(FolderPath, long, long)>(
            Expect.FailedReason(checkedSpace.Accepted, RhinoReason.Unwritable).Subject);
        Assert.Equal(settings.DiskReserve + single, needed);
        RunReading reading = new(None, Alive: false, None, checkedSpace, [view.Id]);
        Assert.Equal((1L, needed - free), Assert.Single(reading.SpaceShortage.ToSeq()));
    }

    [Fact]
    public async Task ADisabledQueueRefusesToStartAndLeavesNoPendingWork() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender off = QueuedRender.Of(new RenderView.Active()) with { Active = false };
        (Fin<Unit> start, RunReading refused) = await RhinoHost.RunAsync((
            from set in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Leave out", queue => queue.Added(off)))
            from result in QueueRun.Act(doc, new RunAct.Start(new QueueTarget.Here())).Try().runFin.As()
            from state in QueueRun.Reading.Read(doc)
            select (result, state)).OnMainThread);

        Expect.FailedReason(start, FinishingReason.NoActiveEntries);
        Assert.True(refused.Work.IsNone);
    }

    [Fact]
    public async Task APreviewKeepsTheViewWithoutStartingANightOrWritingToTheDeliveryFolder() {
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
            from set in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Queue draft", _ => new RenderQueue([entry], capture)))
            from kept in RhinoHost.Observed(
                QueueRun.Reading.Changed(doc).Choose(change => change.After.Kept.ContainsKey(entry.Id) ? Some(change.After) : None),
                QueueRun.Act(doc, new RunAct.Now(entry)))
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
    public async Task AnUnattendedJobReopensItsOwnModelAndDeliversOnlyTheEnabledViewsWithTheirAssignedLooks() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputFolder.Absolute output = new(FolderPath.From(folder.FullName).ThrowIfFail());
        Stem.Literal stem = new(NamePart.Create("Night"));
        OutputCapture capture = new([new OutputTarget.Exr(OutputDepth.Float16)], output, stem, Overwrite: false) {
            Naming = [NameField.View, NameField.Look],
        };
        Look.Stack look = new(Guid.NewGuid(), "Evening", LookPlace.Document, EffectCatalog.Standard.Initial);
        QueuedRender first = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Roof"), Look = Some(look.Id) };
        QueuedRender second = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Court") };
        RenderQueue queue = new([first, QueuedRender.Of(new RenderView.Active()) with { Active = false }, second], capture) {
            Target = new QueueTarget.JobFile(output, stem),
        };

        (QueueJob job, QueuePlan plan, bool containsSphere) = await RhinoHost.RunAsync((
            from sphere in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from saved in LookStorage.Edit(doc, new LookEdit.Saved(look), "Save Evening")
            from work in QueueJob.Of(doc, queue)
            from packed in work.Packed(doc, output, stem)
            from loaded in QueueJob.Read(packed.File)
            from model in IO.lift(loaded.Model.ToFin(Error.New("The job has no model copy")))
            from reopened in new DocumentSource.Read(model).Use(copy =>
                from night in QueuePlan.Inspect(copy, loaded, new QueueSettings())
                select (Plan: night, ContainsSphere: copy.Objects.FindId(sphere) is not null))
            select (loaded, reopened.Plan, reopened.ContainsSphere)).OnMainThread);

        Assert.True(containsSphere);
        Assert.True(job.DeliverOnComplete);
        Assert.Equal(Seq(first.Id, second.Id), plan.Entries.Map(static row => row.Entry.Id));
        Assert.Collection(plan.Batch.Takes,
            take => Assert.Equal(Seq(NamePart.Create("Roof"), NamePart.Create("Evening")), Assert.Single(take.Output.ToSeq()).Scope),
            take => Assert.Equal(NamePart.Create("Court"), Assert.Single(take.Output.ToSeq()).Scope[0]));
    }

    [Fact]
    public async Task AFailedViewGetsOneRetryAfterTheOtherPrintIsSafe() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Rectangle outside = await RhinoHost.RunAsync(IO.lift(() => {
            _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
            RhinoView active = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
            return new Rectangle(active.ActiveViewport.Size.Width, 0, 48, 32);
        }).OnMainThread);
        QueuedRender ready = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(64, 48)) };
        QueuedRender cropped = ready with { Id = Guid.NewGuid(), Region = new RenderRegion.Pixels(outside) };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([cropped, ready]));
        ConcurrentQueue<BatchEvent> events = new();

        (BatchProgress done, Seq<Guid> kept) = await RhinoHost.RunAsync((
            from disabled in Studio.DisableAutoSave
            from job in QueueJob.Of(doc, new RenderQueue(shots, OutputCapture.Default))
            from plan in QueuePlan.Inspect(doc, job, new QueueSettings { KeptSide = 32 })
            from completed in plan.Batch.Run(doc, change => IO.lift(() => events.Enqueue(change)))
            from index in KeptFrames.ReadIndex([cropped.Id, ready.Id])
            select (completed, toSeq(index.Kept.Keys))).OnMainThread);

        Assert.Collection(events.Where(static change => change is not BatchEvent.Progressed),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Deferred>(change).Take),
            change => Assert.Equal(1, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => Assert.Equal(1, Assert.IsType<BatchEvent.Saved>(change).Take),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => {
                BatchEvent.Skipped skipped = Assert.IsType<BatchEvent.Skipped>(change);
                Assert.Equal(0, skipped.Take);
                Expect.FailedReason(Fin.Fail<Unit>(skipped.Reason), RhinoReason.OutOfRange);
            });
        Assert.True(done.Takes[0].SkippedAt.IsSome);
        Assert.True(done.Takes[0].PriorFailure.IsSome);
        Assert.True(done.Takes[1].FinishedAt.IsSome);
        Assert.Equal(1L, done.Completed);
        Assert.Equal(Seq(ready.Id), kept);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.OSX))]
    public async Task AStoppedSunStudyReopensAtTheFirstMissingMinuteWithoutReplacingItsFirstPrint() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath checkpoint = FilePath.From(await fixtures.PathAsync("checkpoint.json")).ThrowIfFail();
        FilePath model = FilePath.From(await fixtures.PathAsync("Garden.3dm")).ThrowIfFail();
        QueuedRender draft = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(64, 48)) };
        (RenderQueue queue, Guid sphere) = await RhinoHost.RunAsync((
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
            from added in RenderQueue.AddedAnimation(doc, AnimationProperties.CaptureTypes.DaySunStudy, draft)
            from held in RenderQueue.Read(doc)
            select (held, scene)).OnMainThread);
        QueuedRender entry = Assert.Single(await fixtures.TakeAsync(Studio.Prints(queue.Entries)));
        OutputCapture capture = OutputCapture.Default with {
            Folder = new OutputFolder.Absolute(FolderPath.From(folder.FullName).ThrowIfFail()),
            Stem = new Stem.Literal(NamePart.Create("Noon")),
        };
        QueueSettings settings = new() { KeptSide = 32 };
        _ = await RhinoHost.RunAsync((
            from saved in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Choose the delivery folder", held => held with { Output = capture }))
            from copied in RhinoHost.Write(doc, model.To())
            select unit).OnMainThread);
        DocumentSource.Window night = new(model) { Close = true };
        Instant started = Instant.FromUtc(2026, 6, 21, 12, 0);
        ConcurrentQueue<int> rendered = new();

        Fin<BatchProgress> stopped = await RhinoHost.RunSafeAsync(Studio.DisableAutoSave.Bind(_ => night.Use(opened =>
            from held in RenderQueue.Read(opened)
            from job in QueueJob.Of(opened, held)
            from plan in QueuePlan.Inspect(opened, job, settings)
            from batch in plan.Batch.Run(opened, change => change switch {
                BatchEvent.Progressed { Progress: { Completed: 1 } progress } =>
                    FilePublication.Write(checkpoint, new QueueProgress(started, progress), QueueProgress.Codec)
                        .Bind(static _ => IO.fail<Unit>(Errors.Cancelled)),
                BatchEvent.Progressed or BatchEvent.Rendering or BatchEvent.Saved or BatchEvent.Deferred or BatchEvent.Skipped => IO.pure(unit),
            })
            select batch)).OnMainThread);

        Assert.True(stopped.RequireFailure().Is(Errors.Cancelled));
        KeptGeneration first = Assert.Single(await RhinoHost.RunAsync(KeptFrames.Index(entry.Id).OnMainThread));
        Assert.Equal(SequenceNumber.MinValue, first.Moment);
        BatchProgress completed = await RhinoHost.RunAsync(Studio.DisableAutoSave.Bind(_ => night.Use(reopened =>
            from read in FilePublication.Read(checkpoint, QueueProgress.Codec)
            from saved in IO.lift(read.ToFin(Error.New("The interrupted run has no checkpoint")))
            from held in RenderQueue.Read(reopened)
            from job in QueueJob.Of(reopened, held)
            from fresh in QueuePlan.Inspect(reopened, job, settings)
            from finished in fresh.Batch.Run(reopened, change => change switch {
                BatchEvent.Rendering { Moment.Number: var number } => IO.lift(() => rendered.Enqueue(Assert.Single(number.ToSeq()).To())),
                BatchEvent.Saved or BatchEvent.Deferred or BatchEvent.Skipped or BatchEvent.Progressed => IO.pure(unit),
            }, Some(saved.Batch))
            select finished)).OnMainThread);

        Assert.Equal([1, 2], rendered);
        Assert.Equal(3L, completed.Completed);
        (Option<KeptGeneration> retained, Option<KeptGeneration> replaced, Seq<Option<DocumentStamp>> stamps) = await RhinoHost.RunAsync((
            from current in KeptFrames.At(entry.Id, 0)
            from previous in KeptFrames.At(entry.Id, 0, previous: true)
            from saved in Seq(0, 1, 2).MapM(moment => KeptFrames.Stamp(entry.Id, moment, KeptSize.Print))
            select (current, previous, saved)).OnMainThread);
        Assert.Equal(Some(first), retained);
        Assert.True(replaced.IsNone);
        Assert.All(stamps, stamp => Assert.True(Assert.Single(stamp.ToSeq()).Objects.ContainsKey(sphere)));
        Assert.Empty(folder.EnumerateFiles());
    }
}
