using System.Collections.Concurrent;
using System.Drawing;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry;
using Xunit;

namespace Darkroom.Tests;

[Collection<RenderCollection>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class NightTests(Fixtures fixtures) {
    [Fact]
    public async Task AnUntitledNightWithNoExportFormatStillNeedsSpaceForItsKeptFrames() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender view = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(1024, 768)) };
        RenderQueue queue = new([view], OutputCapture.Default with { Targets = [] });
        QueueSettings settings = new() { DiskReserve = 0 };

        (QueuePlan plan, RenderFindings findings) = await RhinoHost.RunAsync((
            from job in QueueJob.Of(doc, queue)
            from night in QueuePlan.Of(doc, job, settings)
            from checkedSpace in RenderFindings.Of(night.Checked, Some(QueueChecks.Of(job, new QueueTarget.Here(), settings, long.MaxValue / 2)))
            select (night, checkedSpace)).OnMainThread);

        Assert.True(Assert.Single(plan.Batch.Takes).Output.IsNone);
        Assert.Empty(plan.Checked.Outputs);
        Expect.FailedReason(findings.Accepted, RhinoReason.Unwritable);
    }

    [Fact]
    public async Task AQueueOfDisabledViewsRefusesToStartBeforeCreatingAnyWork() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender off = QueuedRender.Of(new RenderView.Active()) with { Active = false };
        _ = await RhinoHost.RunAsync(RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Leave out", queue => queue.Added(off))).OnMainThread);

        _ = await Expect.FailReasonAsync(QueueRun.Act(doc, new RunAct.Start(new QueueTarget.Here())).OnMainThread, DarkroomReason.NoActiveEntries);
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
        RenderQueue queue = new([first, QueuedRender.Of(new RenderView.Active()) with { Active = false }, second], capture) { Place = QueuePlace.JobFile };

        (QueueJob job, QueuePlan plan, bool containsSphere) = await RhinoHost.RunAsync((
            from sphere in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from saved in LookLibrary.Edit(doc, new LookEdit.Saved(look), "Save Evening")
            from work in QueueJob.Of(doc, queue)
            from packed in work.Packed(doc, output, stem)
            from loaded in QueueJob.Read(packed.File)
            from model in IO.lift(loaded.Model.ToFin(Error.New("The job has no model copy")))
            from reopened in new DocumentSource.Read(model).Use(copy =>
                from night in QueuePlan.Of(copy, loaded, new QueueSettings())
                select (Plan: night, ContainsSphere: copy.Objects.FindId(sphere) is not null))
            select (loaded, reopened.Plan, reopened.ContainsSphere)).OnMainThread);

        Assert.True(containsSphere);
        Assert.True(job.DeliverOnComplete);
        Assert.Equal(Seq(first.Id, second.Id), plan.Names.Map(static row => row.Entry));
        Assert.Collection(plan.Batch.Takes,
            take => Assert.Equal(["Roof", "Evening"], Assert.Single(take.Output.ToSeq()).Scope.Map(static part => part.To()).ToArray()),
            take => Assert.Equal("Court", Assert.Single(take.Output.ToSeq()).Scope[0].To()));
    }

    [Fact]
    public async Task AFailedViewGetsOneRetryAfterTheOtherPrintIsSafe() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Rectangle outside = await RhinoHost.RunAsync(IO.lift(() => {
            _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5));
            return new Rectangle(doc.Views.ActiveView.ActiveViewport.Size.Width, 0, 48, 32);
        }).OnMainThread);
        QueuedRender ready = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(64, 48)) };
        QueuedRender cropped = ready with { Id = Guid.NewGuid(), Region = new RenderRegion.Pixels(outside) };
        Seq<QueuedRender> shots = await fixtures.TakeAsync(Studio.Prints([cropped, ready]));
        ConcurrentQueue<BatchEvent> events = new();

        BatchProgress done = await RhinoHost.RunAsync((
            from job in QueueJob.Of(doc, new RenderQueue(shots, OutputCapture.Default))
            from plan in QueuePlan.Of(doc, job, new QueueSettings { KeptSide = 32 })
            from completed in plan.Batch.Run(doc, change => IO.lift(() => events.Enqueue(change)))
            select completed).OnMainThread);

        Assert.Collection(events.Where(static change => change is not BatchEvent.Progressed),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Deferred>(change).Take),
            change => Assert.Equal(1, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => Assert.Equal(1, Assert.IsType<BatchEvent.Saved>(change).Take),
            change => Assert.Equal(0, Assert.IsType<BatchEvent.Rendering>(change).Take),
            change => Assert.True(RhinoReason.OutOfRange.IsCauseOf(Assert.IsType<BatchEvent.Skipped>(change).Reason)));
        Assert.True(done.Takes[0].SkippedAt.IsSome);
        Assert.Equal(Seq(ready.Id), await RhinoHost.RunAsync(KeptFrames.Held([cropped.Id, ready.Id])));
    }

    [Fact]
    public async Task AStoppedSunStudyReopensAtTheFirstMissingMinuteWithoutReplacingItsFirstPrint() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath checkpoint = FilePath.From(Path.Combine(folder.FullName, "checkpoint.json")).ThrowIfFail();
        QueuedRender draft = QueuedRender.Of(new RenderView.Active()) with { Size = new RenderSize.Fixed(new Size(64, 48)) };
        (RenderQueue queue, Guid sphere) = await RhinoHost.RunAsync((
            from scene in IO.lift(() => {
                using AnimationProperties animation = doc.AnimationProperties;
                animation.CaptureType = AnimationProperties.CaptureTypes.Turntable;
                animation.ViewportName = doc.Views.ActiveView.ActiveViewport.Name;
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
        QueueJob job = await RhinoHost.RunAsync(QueueJob.Of(doc, queue with { Output = capture }).OnMainThread);
        QueuePlan plan = await RhinoHost.RunAsync(QueuePlan.Of(doc, job, settings).OnMainThread);
        Instant started = Instant.FromUtc(2026, 6, 21, 12, 0);
        ConcurrentQueue<int> rendered = new();

        Fin<BatchProgress> stopped = await RhinoHost.RunSafeAsync(plan.Batch.Run(doc, change => change switch {
            BatchEvent.Progressed { Progress: { Completed: 1 } progress } =>
                FilePublication.Write(checkpoint, new QueueProgress(started, progress), QueueProgress.Codec)
                    .Bind(static _ => IO.fail<Unit>(Errors.Cancelled)),
            _ => IO.pure(unit),
        }).OnMainThread);

        Assert.True(stopped.RequireFailure().Is(Errors.Cancelled));
        Option<DocumentStamp> first = await RhinoHost.RunAsync(KeptFrames.Stamp(entry.Id, 0, KeptSize.Print));
        Assert.True(first.IsSome);
        Assert.True((await RhinoHost.RunAsync(KeptFrames.Written(entry.Id, 1, KeptSize.Print))).IsNone);
        BatchProgress completed = await RhinoHost.RunAsync((
            from read in FilePublication.Read(checkpoint, QueueProgress.Codec)
            from saved in IO.lift(read.ToFin(Error.New("The interrupted run has no checkpoint")))
            from fresh in QueuePlan.Of(doc, job, settings)
            from finished in fresh.Batch.Run(doc, change => change switch {
                BatchEvent.Rendering { Moment.Number: var number } => IO.lift(() => rendered.Enqueue(Assert.Single(number.ToSeq()).To())),
                _ => IO.pure(unit),
            }, Some(saved.Batch))
            select finished).OnMainThread);

        Assert.Equal([1, 2], rendered.ToArray());
        Assert.Equal(3L, completed.Completed);
        Assert.True((await RhinoHost.RunAsync(KeptFrames.Written(entry.Id, 0, KeptSize.Print, KeptSlot.Previous))).IsNone);
        Seq<Option<DocumentStamp>> stamps = await RhinoHost.RunAsync(Seq(0, 1, 2).MapM(moment => KeptFrames.Stamp(entry.Id, moment, KeptSize.Print)));
        Assert.All(stamps, stamp => Assert.Contains(sphere, Assert.Single(stamp.ToSeq()).Objects.Keys));
        Assert.Equal(checkpoint.To(), Assert.Single(Directory.EnumerateFiles(folder.FullName)));
    }
}
