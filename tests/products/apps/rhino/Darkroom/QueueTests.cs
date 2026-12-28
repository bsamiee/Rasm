using System.Drawing;
using System.Globalization;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Records;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueueTests {
    private static readonly Instant s_at = Instant.FromUnixTimeSeconds(60);

    [Fact]
    public void DuplicatingAMiddleViewSkipsReservedNamesAndOnlyTheCopyGetsANewIdentity()
        => Assert.All(Enumerable.Range(1, 77), static occupied => {
            QueuedRender source = QueuedRender.Of(new RenderView.Named("South")) with {
                Name = Some("Terrace"),
                Look = Some(Guid.NewGuid()),
                Size = new RenderSize.Fixed(new Size(3072, 2048)),
                Region = new RenderRegion.Pixels(new Rectangle(24, 16, 1024, 768)),
                Overscan = 0.125,
                Clay = Some(new Clay()),
            };
            QueuedRender first = QueuedRender.Of(new RenderView.Active());
            Seq<QueuedRender> reserved = toSeq(Enumerable.Range(1, occupied)).Map(static index => Numbered(index) with { Active = false }).Strict();
            ViewList list = new([first, source, QueuedRender.Of(new RenderView.Named("Terrace copy")), .. reserved, Numbered(occupied + 2)], OutputCapture.Default);

            ViewList after = list.Duplicated(source.Id);

            QueuedRender copy = after.Entries[2];
            Assert.Distinct(after.Entries.Map(static shot => shot.Id));
            Assert.Equal(source with { Id = copy.Id, Name = Some(string.Create(CultureInfo.InvariantCulture, $"Terrace {occupied + 1}")) }, copy);
            Assert.Equal(list.Entries, after.Removed(copy.Id).Entries);

            static QueuedRender Numbered(int index) => QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"Terrace {index}")));
        });

    [Fact]
    public void AViewAskedForAgainKeepsItsKeyAndAnyChangeToTheViewOrTheModelTakesAnother() {
        QueuedRender roof = Studio.Shot("Roof");
        DocumentStamp model = new([], [(SceneInvalidation.Light, 1u)]);
        ViewWork work = new(Guid.CreateVersion7(), roof, ViewWork.Encoded(EffectCatalog.Standard.Initial).ThrowIfFail(), OutputCapture.Default) { Date = Some(new LocalDate(2026, 12, 27)) };

        Assert.Equal(work.Key(model), (work with { Run = Guid.CreateVersion7(), Date = Some(new LocalDate(2026, 12, 28)) }).Key(model));
        Assert.Distinct(Seq(
            work.Key(model),
            work.Key(new DocumentStamp([], [(SceneInvalidation.Light, 2u)])),
            (work with { Entry = roof with { Look = Some(Guid.NewGuid()) } }).Key(model),
            (work with { Grade = ViewWork.Encoded(EffectChain.Empty).ThrowIfFail() }).Key(model),
            (work with { Output = work.Output with { Delivers = true } }).Key(model)).Map(static key => key.ThrowIfFail()), StringComparer.Ordinal);
    }

    [Fact]
    public void ARunCanBeResumedOnlyWhileNobodyRendersItAndSomethingIsLeft() {
        Seq<(JobState State, bool Working, bool Running, bool Resumable)> cases = [
            (new JobState.Rendering(new WorkerId("studio", 1, s_at)), false, true, false),
            (new JobState.Rendering(new WorkerId("studio", 1, s_at)) { Paused = true }, true, true, false),
            (new JobState.Waiting([]), true, false, false),
            (new JobState.Waiting([]), false, false, true),
            (new JobState.Rendering(new WorkerId("laptop", 1, s_at)) { Silent = Some(s_at) }, false, false, true),
            (new JobState.Cancelled(s_at), false, false, true),
            (new JobState.Failed(s_at, "Out of memory"), false, false, false),
            (new JobState.Finished(s_at), false, false, false),
        ];

        Assert.All(cases, static row => {
            RunReading reading = new(Some(Studio.Run((Studio.Shot("Roof"), row.State, 0))), new RenderFindings([]), []) { Working = row.Working };
            Assert.Equal((row.Running, row.Resumable), (reading.Running, reading.CanResume));
        });
    }

    [Fact]
    public void RecheckingThePlanLeavesOutOnlyTheViewWithTheNewRefusal() {
        QueuedRender roof = Studio.Shot("Roof");
        QueuedRender gate = Studio.Shot("Gate");
        RenderFinding missing = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Missing, "Zinc.png")) { Jobs = [0] };
        RunReading first = new(None, new RenderFindings([missing]), [roof.Id, gate.Id]);
        RunReading reordered = first with { Planned = [gate.Id, roof.Id] };
        RunReading repaired = reordered with { Findings = new RenderFindings([missing with { Grade = CheckGrade.Caution }]) };

        Assert.Equal([roof.Id], first.Refusals.Keys);
        Assert.Equal([gate.Id], reordered.Refusals.Keys);
        Assert.Empty(repaired.Refusals);
    }

    [Fact]
    public void SkippedViewsCostNoTimeAndADeferredViewHasNoFinishClockUntilAFrameHasBeenTimed() {
        Instant now = Instant.FromUtc(2026, 12, 16, 23, 59);
        NodaTime.Duration left = NodaTime.Duration.FromMinutes(7);
        ViewRun deferred = Studio.Run((Studio.Shot("Gate"), new JobState.Finished(now), 1), (Studio.Shot("Roof"), new JobState.Failed(now, "Renderer refused the roof"), 0),
            (Studio.Film("Pool"), new JobState.Waiting([]) { Reason = Some("Out of memory") }, 0));
        ViewRun timed = deferred with { Jobs = deferred.Jobs.Map(job => job.Job.Ended ? job : job with { Job = job.Job with { Finishes = Some(now + left) } }).Strict() };

        Assert.Equal((Some(left), Some(now + left)), Forecast(timed));
        Assert.Equal((Option<NodaTime.Duration>.None, Option<Instant>.None), Forecast(deferred));

        (Option<NodaTime.Duration>, Option<Instant>) Forecast(ViewRun run) {
            RunReading reading = new(Some(run), new RenderFindings([]), []);
            RunTimeline timeline = reading.Timeline(run.Entries, now, TimelinePhase.Run);
            Assert.Equal(Some(1d / 6d), reading.Share);
            return (timeline.Remaining, timeline.Finish);
        }
    }
}
