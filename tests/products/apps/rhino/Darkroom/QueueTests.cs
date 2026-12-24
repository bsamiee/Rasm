using System.Drawing;
using System.Globalization;
using CsCheck;
using Darkroom.Output;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueueTests {
    [Fact]
    public void DuplicatingAMiddleViewSkipsReservedNamesAndOnlyTheCopyGetsANewIdentity()
        => Assert.All(Enumerable.Range(1, 77), static occupied => {
            QueuedRender source = QueuedRender.Of(new RenderView.Named("South")) with {
                Name = Some("Terrace"),
                Look = Some(Guid.NewGuid()),
                Size = new RenderSize.Fixed(new System.Drawing.Size(3072, 2048)),
                Region = new RenderRegion.Pixels(new Rectangle(24, 16, 1024, 768)),
                Overscan = 0.125,
                Clay = Some(new Clay()),
            };
            QueuedRender first = QueuedRender.Of(new RenderView.Active());
            Seq<QueuedRender> reserved = toSeq(Enumerable.Range(1, occupied)).Map(static index =>
                QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"Terrace {index}"))) with { Active = false }).Strict();
            QueuedRender named = QueuedRender.Of(new RenderView.Named("Terrace copy"));
            QueuedRender beyond = QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"Terrace {occupied + 2}")));
            RenderQueue queue = new([first, source, named, .. reserved, beyond], OutputCapture.Default);
            RenderQueue after = queue.Duplicated(source.Id);
            QueuedRender copy = after.Entries[2];

            Assert.Distinct(after.Entries.Map(static shot => shot.Id));
            Assert.Equal(source with { Id = copy.Id, Name = Some(string.Create(CultureInfo.InvariantCulture, $"Terrace {occupied + 1}")) }, copy);
            Assert.Equal(queue.Entries, after.Removed(copy.Id).Entries);
        });

    [Fact]
    public void OnlyTheSameSavedModelWithTheSameOrderedShotsAndDeliveryCanReuseACheckpoint() {
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender yard = QueuedRender.Of(new RenderView.Named("Yard"));
        QueueJob job = new(Some(FilePath.Create(Path.GetFullPath("Pavilion.3dm"))), 1, [roof, yard], OutputCapture.Default, 9);
        QueueJob reopened = job with { Document = 2, Priority = 7, Starts = Some(new LocalTime(22, 15)) };

        Assert.Equal(job.Partition.ThrowIfFail(), reopened.Partition.ThrowIfFail());
        QueueJob[] unrelated = [
            job,
            reopened with { Entries = [yard, roof] },
            reopened with { Entries = [roof, yard with { Look = Some(Guid.NewGuid()) }] },
            reopened with { DeliverOnComplete = true },
            reopened with { Model = Some(FilePath.Create(Path.GetFullPath("Annex.3dm"))) },
            job with { Model = None },
            reopened with { Model = None },
        ];
        Assert.Distinct(unrelated.Select(static other => other.Partition.ThrowIfFail()), StringComparer.Ordinal);
    }

    [Fact]
    public void RecheckingThePlanLeavesOutOnlyTheViewWithTheNewRefusal() {
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        RenderQueue queue = RenderQueue.Empty.Added(roof, gate);
        RenderFinding missing = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Missing, "Zinc.png")) { Job = Some(0) };
        RunReading first = new(None, Alive: false, None, new RenderFindings([missing]), [roof.Id, gate.Id]);
        RunReading reordered = first with { Planned = [gate.Id, roof.Id] };
        RunReading repaired = reordered with { Findings = new RenderFindings([missing with { Grade = CheckGrade.Caution }]) };

        Assert.Equal(Seq(roof with { Active = false }, gate), first.Passing(queue).Entries);
        Assert.Equal(Seq(roof, gate with { Active = false }), reordered.Passing(queue).Entries);
        Assert.Equal(queue.Entries, repaired.Passing(queue).Entries);
    }

    public static TheoryData<WorkStatus, bool, bool, bool, bool, bool> Recovery
        => new() {
            { WorkStatus.Leased, true, true, false, true, false },
            { WorkStatus.Leased, true, true, true, true, true },
            { WorkStatus.Leased, false, false, false, false, true },
            { WorkStatus.Leased, false, true, false, false, true },
            { WorkStatus.Ready, false, false, false, false, false },
            { WorkStatus.Ready, false, true, false, false, true },
            { WorkStatus.Cancelled, false, false, false, false, false },
            { WorkStatus.Cancelled, false, true, false, false, true },
            { WorkStatus.DeadLettered, false, true, false, false, false },
            { WorkStatus.Completed, false, true, false, false, false },
        };

    [Theory]
    [MemberData(nameof(Recovery))]
    public void APausedNightKeepsItsLeaseWhileAnAbandonedOrStoppedNightCanBeRecovered(
        WorkStatus status, bool alive, bool checkpoint, bool paused, bool running, bool interrupted) {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        QueueProgress saved = new(Instant.FromUnixTimeSeconds(0), new BatchProgress([new TakeProgress(shot.Id)]));
        RunReading reading = new(Some(Studio.Work(status, [shot], checkpoint ? Some(saved) : None)), alive, None, new RenderFindings([]), []) { Paused = paused };

        Assert.Equal((running, interrupted), (reading.Running, reading.Interrupted));
    }

    [Fact]
    public void SkippedViewsCostNoTimeAndAnUnmeasuredSeriesUsesTheSavedFrameRateAcrossMidnight()
        => Gen.Int[2, 120].Select(Gen.Int[61, 3600], Gen.Int[1, 200], Gen.Int[1, 120]).Sample(static (count, render, setup, save) => {
            QueuedRender first = QueuedRender.Of(new RenderView.Active());
            QueuedRender lost = QueuedRender.Of(new RenderView.Named("Roof"));
            AnimationSequence sequence = new(new AnimationKind.Turntable([], []), count, "Pool", None, None, AnimationQuality.Rendered);
            QueuedRender last = QueuedRender.Of(new RenderView.Specific("Pool")) with { Series = Some(new AnimationSeries(sequence)) };
            QueueJob job = new(None, 1, [first, lost, last], OutputCapture.Default, 9);
            Instant now = Instant.FromUtc(2026, 12, 16, 23, 59);
            FrameTiming timing = new(NodaTime.Duration.FromSeconds(setup), NodaTime.Duration.FromSeconds(render), NodaTime.Duration.FromSeconds(save));
            TakeProgress done = new(first.Id, [new ShotReceipt(None, Some(timing))]);
            TakeProgress skipped = new(lost.Id) { PriorFailure = Some("Renderer refused the roof"), SkippedAt = Some(now) };
            QueueProgress progress = new(now - NodaTime.Duration.FromHours(2), new BatchProgress([done, skipped, new TakeProgress(last.Id)]));
            NodaTime.Duration left = NodaTime.Duration.FromSeconds((long)(setup + render + save) * count);

            QueueEstimate estimate = QueueEstimate.Of(job, progress, now);

            Assert.Equal(Some((left, now + left)), estimate.Prediction);
            Assert.Equal((1L, count + 2L), (estimate.Completed, estimate.Total));
        });

    [Fact]
    public void ADeferredViewHasNoFinishClockUntilAFrameHasBeenTimed() {
        QueuedRender entry = QueuedRender.Of(new RenderView.Active());
        QueueJob job = new(None, 1, [entry], OutputCapture.Default, 9);
        TakeProgress deferred = new(entry.Id) { Attempts = 1, PriorFailure = Some("Out of memory") };
        Instant now = Instant.FromUtc(2026, 12, 16, 20, 12);
        QueueProgress progress = new(now - NodaTime.Duration.FromMinutes(7), new BatchProgress([deferred]));

        Assert.True(QueueEstimate.Of(job, progress, now).Prediction.IsNone);
    }
}
