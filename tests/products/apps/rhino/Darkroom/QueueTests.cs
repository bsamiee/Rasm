using System.Drawing;
using System.Globalization;
using Darkroom.Output;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueueTests {
    private static readonly Instant s_at = Instant.FromUnixTimeSeconds(60);
    private static readonly CameraView s_camera = new(Plane.WorldXY, new Point3d(0, 0, -10), new CameraLens.Parallel(2),
        new FrustumWindow(-1, 1, -1, 1, 1, 50), Studio.Print.Size, LengthUnit.Meters);

    [Fact]
    public void DuplicatingAMiddleViewSkipsReservedNamesAndOnlyTheCopyGetsANewIdentity()
        => Assert.All(Enumerable.Range(1, 77), static occupied => {
            QueuedRender source = QueuedRender.Of(RenderView.Named("South")) with {
                Name = Some("Terrace"),
                Look = Some(Guid.NewGuid()),
                Size = new RenderSize(new Size(3072, 2048)),
                Region = Some<RenderRegion>(new RenderRegion.Pixels(new Rectangle(24, 16, 1024, 768))),
                Overscan = 0.125,
                Clay = Some(new Clay()),
            };
            QueuedRender first = QueuedRender.Of(RenderView.Active);
            Seq<QueuedRender> reserved = toSeq(Enumerable.Range(1, occupied)).Map(static index => Numbered(index) with { Active = false }).Strict();
            ViewList list = new([first, source, QueuedRender.Of(RenderView.Named("Terrace copy")), .. reserved, Numbered(occupied + 2)], OutputCapture.Default);

            ViewList after = list.Duplicated(source.Id);

            QueuedRender copy = after.Entries[2];
            Assert.Distinct(after.Entries.Map(static shot => shot.Id));
            Assert.Equal(source with { Id = copy.Id, Name = Some(string.Create(CultureInfo.InvariantCulture, $"Terrace {occupied + 1}")) }, copy);
            Assert.Equal(list.Entries, after.Removed(copy.Id).Entries);

            static QueuedRender Numbered(int index) => QueuedRender.Of(RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"Terrace {index}")));
        });

    [Fact]
    public void AViewAskedForAgainKeepsItsKeyAndAnyChangeToTheViewOrTheModelTakesAnother() {
        QueuedRender roof = Studio.Shot("Roof");
        DocumentStamp model = new([], [(SceneInvalidation.Light, 1u)]);
        ViewWork work = new(Guid.CreateVersion7(), roof, ViewWork.Effects.Encode(EffectCatalog.Standard.Initial).ThrowIfFail(), OutputCapture.Default) { Date = Some(new LocalDate(2026, 12, 27)) };

        Assert.Equal(Key(work), Key(work with { Run = Guid.CreateVersion7(), Date = Some(new LocalDate(2026, 12, 28)) }));
        Assert.Equal(Key(work), Key(work with { Entry = roof with { Name = Some("Terrace") } }));
        Assert.Distinct(Seq(
            Key(work),
            work.Key(new DocumentStamp([], [(SceneInvalidation.Light, 2u)]), s_camera, None, []).ThrowIfFail(),
            Key(work with { Entry = roof with { Look = Some(Guid.NewGuid()) } }),
            Key(work with { Grade = ViewWork.Effects.Encode(EffectChain.Empty).ThrowIfFail() }),
            Key(work with { Output = work.Output with { Delivers = true } })), StringComparer.Ordinal);

        string Key(ViewWork view) => view.Key(model, s_camera, None, []).ThrowIfFail();
    }

    [Fact]
    public void RetryRequiresTheSameCameraOutputPathAndProofCaption() {
        QueuedRender roof = Studio.Shot("Roof");
        DocumentStamp model = new([], []);
        OutputCapture delivery = OutputCapture.Default with { Delivers = true, Proof = Some(new ProofPaper()), Naming = [NameField.View, NameField.Look, NameField.Date] };
        ViewWork work = new(Guid.CreateVersion7(), roof, ViewWork.Effects.Encode(EffectCatalog.Standard.Initial).ThrowIfFail(), delivery);
        FileOutput files = delivery.Output with { Stem = new Stem.Literal(NamePart.Create(roof.Label)), Scope = [NamePart.Create("Evening"), NamePart.Create("2026-12-27")] };
        Seq<string> caption = [roof.Label, "Evening"];
        QueuedJob job = ViewRendering.Program.Job(roof.Label, roof.Frames, work).ThrowIfFail() with {
            Key = work.Key(model, s_camera, files, caption).ThrowIfFail(),
            State = new JobState.Cancelled(s_at),
        };
        ViewJob stopped = new(job, work, ViewFrames.Empty);

        Assert.True(Resumes(s_camera, files, caption));
        Assert.False(Resumes(s_camera with { Frame = Plane.WorldYZ }, files, caption));
        Assert.False(Resumes(s_camera, files with { Stem = new Stem.Literal(NamePart.Create("Terrace")) }, caption));
        Assert.False(Resumes(s_camera, files with { Scope = [NamePart.Create("Dusk"), files.Scope[1]] }, caption));
        Assert.False(Resumes(s_camera, files with { Scope = [files.Scope[0], NamePart.Create("2026-12-28")] }, caption));
        Assert.False(Resumes(s_camera, files, [roof.Label, "Dusk"]));
        Assert.False(stopped.CanResume(None));

        bool Resumes(CameraView camera, FileOutput output, Seq<string> printed) => stopped.CanResume(work.Key(model, camera, output, printed).ThrowIfFail());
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
            RunReading reading = new(Some(Studio.Run((Studio.Shot("Roof"), row.State, 0))), [], []) { Working = row.Working };
            Assert.Equal((row.Running, row.Resumable), (reading.Running, reading.CanResume));
        });
    }

    [Fact]
    public void RecheckingThePlanLeavesOutOnlyTheViewWithTheNewRefusal() {
        QueuedRender roof = Studio.Shot("Roof");
        QueuedRender gate = Studio.Shot("Gate");
        RenderFinding missing = new(Fault.Of(RhinoReason.Missing, "Zinc.png"), Refuses: true) { Jobs = [0] };
        RunReading first = new(None, [missing], [roof.Id, gate.Id]);
        RunReading reordered = first with { Planned = [gate.Id, roof.Id] };
        RunReading repaired = reordered with { Findings = [missing with { Refuses = false }] };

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
        ViewRun timed = new(deferred.Id, deferred.Jobs.Map(job => job.Job.Ended ? job : job with { Job = job.Job with { Finishes = Some(now + left) } }).Strict());

        Assert.Equal((Some(left), Some(now + left)), Forecast(timed));
        Assert.Equal((Option<NodaTime.Duration>.None, Option<Instant>.None), Forecast(deferred));

        (Option<NodaTime.Duration>, Option<Instant>) Forecast(ViewRun run) {
            RunReading reading = new(Some(run), [], []);
            RunTimeline timeline = reading.Timeline(run.Entries, now, TimelinePhase.Run);
            Assert.Equal(Some(1d / 6d), reading.Share);
            return (timeline.Remaining, timeline.Finish);
        }
    }
}
