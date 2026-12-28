using System.Globalization;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Effects;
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
    public void ACopyStandsAfterItsViewUnderTheFirstFreeNameWithAnIdentityOfItsOwn() {
        QueuedRender source = Studio.Shot("Terrace") with { Look = Some(Guid.NewGuid()), Size = new RenderSize.Fixed(new System.Drawing.Size(3072, 2048)), Overscan = 0.125 };
        Seq<QueuedRender> others = Seq("Terrace copy", "Terrace 2", "TERRACE 3").Map(Studio.Shot).Strict();
        ViewList list = new(source.Cons(others), OutputCapture.Default);

        ViewList after = list.Duplicated(source.Id);

        QueuedRender copy = after.Entries[1];
        Assert.DoesNotContain(copy.Id, list.Entries.Map(static entry => entry.Id));
        Assert.Equal(Seq(source, source with { Id = copy.Id, Name = Some("Terrace 4") }) + others, after.Entries);
    }

    [Fact]
    public void AViewAskedForAgainKeepsItsKeyAndAnyChangeToTheViewOrTheModelTakesAnother() {
        QueuedRender roof = Studio.Shot("Roof");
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
    public void AStopNamesTheFrameItsRunGoesOnAtAndAFinishNamesWhatItLeftOut() {
        CultureInfo culture = CultureInfo.GetCultureInfo("en-US");
        QueueNotice.Stopped stopped = QueueNotice.Stopped.Of(Studio.Run((Studio.Shot("Gate"), new JobState.Finished(s_at), 1),
            (Studio.Film("Stair"), new JobState.Cancelled(s_at), 2), (Studio.Shot("Court"), new JobState.Cancelled(s_at), 0)));

        Assert.Equal("Stopped. 1 of 3 saved, Resume starts at frame 3 of Stair", stopped.Description(DateTimeZone.Utc, culture));
        Assert.Equal("12 of 13 ready. L'été {5} was left out. Façade.exr",
            new QueueNotice.Complete(12, 13, [("L'été {5}", "Façade.exr")], None).Description(DateTimeZone.Utc, culture));
    }
}
