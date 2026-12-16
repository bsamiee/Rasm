using System.Drawing;
using System.Globalization;
using CsCheck;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Xunit;

namespace Darkroom.Tests;

public sealed class QueueTests {
    [Fact]
    public void DuplicatingAViewReservesTheNextFreeNameAndLeavesBothShotsIndependentlyEditable()
        => Gen.Int[1, 78].Sample(static occupied => {
            QueuedRender original = QueuedRender.Of(new RenderView.Named("South")) with {
                Name = Some("Terrace"),
                Look = Some(Guid.NewGuid()),
                Size = new RenderSize.Fixed(new Size(3072, 2048)),
                Region = new RenderRegion.Pixels(new Rectangle(24, 16, 1024, 768)),
                Overscan = 0.125,
                Clay = Some(new Clay()),
            };
            Seq<QueuedRender> others = toSeq(Enumerable.Range(1, occupied).Select(index =>
                QueuedRender.Of(new RenderView.Active()) with {
                    Name = Some($"Terrace {index.ToString(CultureInfo.InvariantCulture)}"),
                    Active = false,
                })).Strict();
            RenderQueue before = new([original, .. others], OutputCapture.Default);

            RenderQueue after = before.Duplicated(original.Id);
            QueuedRender copy = after.Entries[1];

            Assert.Equal($"Terrace {(occupied + 1).ToString(CultureInfo.InvariantCulture)}", copy.Label);
            Assert.Equal(7, copy.Id.Version);
            Assert.Equal(original, copy with { Id = original.Id, Name = original.Name });
            Assert.Equal(before, after.Removed(copy.Id));
            Assert.Equal(copy, after.Replaced(original with { Look = None }).Entries[1]);
        });

    [Fact]
    public void ReopeningAFileCanChangeProcessAndScheduleButCannotResumeADifferentShotList()
        => Gen.Int[1, 80].Sample(static count => {
            FilePath file = FilePath.From(Path.GetFullPath("Pavilion.3dm")).ThrowIfFail();
            Seq<QueuedRender> views = toSeq(Enumerable.Range(1, count).Select(static index =>
                QueuedRender.Of(new RenderView.Named(index.ToString(CultureInfo.InvariantCulture))))).Strict();
            QueueJob job = new(Some(file), 1, views, OutputCapture.Default, 9);
            QueueJob reopened = job with { Document = 2, Priority = 7, Starts = Some(new LocalTime(22, 15)) };
            QueuedRender changed = views[0] with { Look = Some(Guid.NewGuid()) };
            string partition = job.Partition.ThrowIfFail();

            Assert.Equal(partition, reopened.Partition.ThrowIfFail());
            Assert.NotEqual(partition, (reopened with { Entries = changed.Cons(views.Tail) }).Partition.ThrowIfFail());
            Assert.NotEqual(partition, (reopened with { Model = Some(FilePath.From(Path.GetFullPath("Annex.3dm")).ThrowIfFail()) }).Partition.ThrowIfFail());
            Assert.NotEqual((job with { Model = None }).Partition.ThrowIfFail(), (reopened with { Model = None }).Partition.ThrowIfFail());
        });

    public static TheoryData<WorkStatus, bool, bool, bool, bool> Recovery => new() {
        { WorkStatus.Leased, true, true, true, false },
        { WorkStatus.Leased, false, false, false, true },
        { WorkStatus.Leased, false, true, false, true },
        { WorkStatus.Ready, false, false, false, false },
        { WorkStatus.Ready, false, true, false, true },
        { WorkStatus.Cancelled, false, false, false, false },
        { WorkStatus.Cancelled, false, true, false, true },
        { WorkStatus.DeadLettered, false, true, false, false },
        { WorkStatus.Completed, false, true, false, false },
    };

    [Theory]
    [MemberData(nameof(Recovery))]
    public void ResumeIsOfferedOnlyForAnAbandonedLeaseOrUnfinishedSavedWork(
        WorkStatus status, bool alive, bool checkpoint, bool running, bool resumable) {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        QueueJob job = new(None, 1, [entry], OutputCapture.Default, 9);
        QueueProgress saved = new(Instant.FromUnixTimeSeconds(0), new BatchProgress([new TakeProgress(None, [], None)]));
        WorkItem<QueueJob, QueueProgress> work = new(
            WorkId.Create(Guid.NewGuid()), job.Partition.ThrowIfFail(), status, job, checkpoint ? Some(saved) : None,
            None, None, 1, 3, 0, saved.Started, saved.Started, None);

        RunReading reading = new(Some(work), alive, None, new RenderFindings([]));

        Assert.Equal((running, resumable), (reading.Running, reading.Interrupted));
    }

    [Fact]
    public void AFailedViewAddsNoTimeToTheForecastForTheRemainingPrint()
        => Gen.Int[1, 3600].Select(Gen.Int[1, 200], Gen.Int[1, 120]).Sample(static (render, setup, save) => {
            QueuedRender first = QueuedRender.Of(new RenderView.Active());
            QueuedRender lost = QueuedRender.Of(new RenderView.Named("Roof"));
            QueuedRender last = QueuedRender.Of(new RenderView.Named("Pool"));
            QueueJob job = new(None, 1, [first, lost, last], OutputCapture.Default, 9);
            Instant now = Instant.FromUtc(2026, 12, 16, 23, 59);
            FrameTiming timing = new(NodaTime.Duration.FromSeconds(setup), NodaTime.Duration.FromSeconds(render), NodaTime.Duration.FromSeconds(save));
            TakeProgress done = new(Some(SequenceNumber.MinValue), [Some(timing)], None);
            TakeProgress skipped = new(None, [], None) { Skipped = Some("Renderer refused the roof"), SkippedAt = Some(now) };
            QueueProgress progress = new(now - NodaTime.Duration.FromHours(2), new BatchProgress([done, skipped, new TakeProgress(None, [], None)]));
            NodaTime.Duration left = NodaTime.Duration.FromSeconds(setup + render + save);

            QueueEstimate estimate = QueueEstimate.Of(job, progress, now, sampled: false);

            Assert.Equal(Some((left, now + left)), estimate.Prediction);
            Assert.Equal(1L, estimate.Completed);
        });
}
