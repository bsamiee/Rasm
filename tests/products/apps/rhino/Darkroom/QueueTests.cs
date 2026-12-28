using System.Drawing;
using System.Globalization;
using Darkroom.Output;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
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
            ViewList queue = new([first, source, named, .. reserved, beyond], OutputCapture.Default);
            ViewList after = queue.Duplicated(source.Id);
            QueuedRender copy = after.Entries[2];

            Assert.Distinct(after.Entries.Map(static shot => shot.Id));
            Assert.Equal(source with { Id = copy.Id, Name = Some(string.Create(CultureInfo.InvariantCulture, $"Terrace {occupied + 1}")) }, copy);
            Assert.Equal(queue.Entries, after.Removed(copy.Id).Entries);
        });

    [Fact]
    public void AViewAskedForAgainKeepsItsKeyAndAnyChangeToTheViewOrTheModelTakesAnother() {
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        DocumentStamp model = new([], 1u);
        ViewWork work = new(Guid.CreateVersion7(), roof, ViewWork.Encoded(EffectCatalog.Standard.Initial).ThrowIfFail(), OutputCapture.Default) { Date = Some(new LocalDate(2026, 12, 27)) };

        Assert.Equal(work.Key(model), (work with { Run = Guid.CreateVersion7(), Date = Some(new LocalDate(2026, 12, 28)) }).Key(model));
        Assert.Distinct(Seq(
            work.Key(model),
            work.Key(new DocumentStamp([], 2u)),
            (work with { Entry = roof with { Look = Some(Guid.NewGuid()) } }).Key(model),
            (work with { Grade = ViewWork.Encoded(EffectChain.Empty).ThrowIfFail() }).Key(model),
            (work with { Delivers = true }).Key(model)).Map(static key => key.ThrowIfFail()), StringComparer.Ordinal);
    }

    [Fact]
    public void RecheckingThePlanLeavesOutOnlyTheViewWithTheNewRefusal() {
        QueuedRender roof = QueuedRender.Of(new RenderView.Named("Roof"));
        QueuedRender gate = QueuedRender.Of(new RenderView.Named("Gate"));
        RenderFinding missing = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Missing, "Zinc.png")) { Job = Some(0) };
        RunReading first = new(None, new RenderFindings([missing]), [roof.Id, gate.Id]);
        RunReading reordered = first with { Planned = [gate.Id, roof.Id] };
        RunReading repaired = reordered with { Findings = new RenderFindings([missing with { Grade = CheckGrade.Caution }]) };

        Assert.Equal([roof.Id], first.Refusals.Keys);
        Assert.Equal([gate.Id], reordered.Refusals.Keys);
        Assert.Empty(repaired.Refusals);
    }

    [Fact]
    public void ARunCanBeResumedOnlyWhileNobodyRendersItAndSomethingIsLeft() {
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        Instant at = Instant.FromUnixTimeSeconds(60);
        Seq<(JobState State, bool Working, bool Running, bool Resumable)> cases = [
            (Studio.Rendering, false, true, false),
            (new JobState.Waiting(new JobWait.Person()), true, true, false),
            (new JobState.Waiting(new JobWait.Turn([])), true, false, false),
            (new JobState.Waiting(new JobWait.Turn([])), false, false, true),
            (new JobState.Waiting(new JobWait.Machine("laptop", at)), false, false, true),
            (new JobState.Cancelled(at), false, false, true),
            (new JobState.Failed(at, "Out of memory"), false, false, false),
            (new JobState.Finished(at), false, false, false),
        ];

        Assert.All(cases, row => {
            RunReading reading = new(Some(Studio.Run((shot, row.State, 0))), new RenderFindings([]), []) { Working = row.Working };
            Assert.Equal((row.Running, row.Resumable), (reading.Running, reading.CanResume));
        });
    }
}
