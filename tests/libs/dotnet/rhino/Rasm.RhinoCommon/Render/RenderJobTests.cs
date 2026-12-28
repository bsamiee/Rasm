using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderJobTests {

    // --- [CHECKS]

    [Fact]
    public async Task PreflightKeepsRefusalsInCheckOrderWithTheirJobNumbersAndExcludesCautionsFromFailure() {
        RenderView absent = new RenderView.Named(Guid.NewGuid().ToString());
        RenderJob view = new() { View = Some(absent) };
        RenderJob snapshot = new() { View = Some<RenderView>(new RenderView.Snapshot(Guid.NewGuid().ToString())), Overscan = 0.1d };
        Error caution = Fault.Of(RhinoReason.Unavailable, typeof(RenderJob));
        RenderCheck advice = new(_ => IO.pure(Seq(new RenderFinding(CheckGrade.Caution, caution))));
        RenderFindings findings = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            RenderFindings.Of(new RenderPlan(doc, [new RenderJob(), view, snapshot], []),
                Some(Seq(RenderCheck.OverscanPossible, advice, RenderCheck.ViewExists)))));

        Assert.Equal(Seq(Some(2), Option<int>.None, Some(1), Some(2)), findings.Found.Map(static finding => finding.Job));
        Assert.Equal(Seq(Some(RhinoReason.Unsupported), Some(RhinoReason.Missing), Some(RhinoReason.Missing)),
            findings.Accepted.RequireFailure().Failures<Fault<RhinoReason>>().Map(static error => error.Reason));
    }

    // --- [FRAMES]

    [Theory]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NaN)]
    [InlineData(0d)]
    [InlineData(-1d)]
    public Task APlaybackRateMustBeFiniteAndAdvanceTime(double rate)
        => RhinoHost.RunAsync(IO.lift(static () => SunWindow.Season(new LocalDate(2024, 2, 28), new LocalDate(2024, 3, 1), new LocalTime(12, 0), Period.FromDays(1)))
            .Bind(study => IO.lift(() => {
                Expect.FailedReason(JobFrame.Of(study, rate), RhinoReason.OutOfRange);
            })).OnMainThread);

    [Fact]
    public Task AStudySteppingAcrossLeapDayKeepsFrameNumbersAndPlaybackTimeIndependentOfCalendarTime() {
        LocalDate start = new(2024, 2, 27);
        LocalTime noon = new(12, 0);
        return RhinoHost.RunAsync((
            from window in IO.lift(() => SunWindow.Season(start, new LocalDate(2024, 3, 3), noon, Period.FromDays(2)))
            from shots in IO.lift(JobFrame.Of(window, 2d))
            from observed in IO.lift(() => {
                Assert.Equal(Seq(start.At(noon), new LocalDate(2024, 2, 29).At(noon), new LocalDate(2024, 3, 2).At(noon)), window.Frames);
                Assert.Equal(Seq(0, 1, 2).Map(static index => Some(SequenceNumber.From(index).ThrowIfFail())), shots.Map(static shot => shot.Number));
                Assert.Equal(Seq(0, 500, 1000).Map(static ms => Some(NodaTime.Duration.FromMilliseconds(ms))), shots.Map(static shot => shot.Time));
            })
            select unit).OnMainThread);
    }
}
