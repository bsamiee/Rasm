using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Render.Renderers;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderProgressTests {
    private static readonly Instant s_start = Instant.FromUnixTimeSeconds(0);

    private static RenderProgress Running(bool capture, Option<int> limit) => new(new System.Drawing.Size(3, 2), s_start, Pass: 5, limit, capture);

    [Fact]
    public void PausingTwiceAndResumingTwiceExcludesTheEntirePauseExactlyOnce() {
        RenderProgress running = Running(capture: true, Some(4))
            .With(new RenderControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(2))
            .With(new RenderControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(5))
            .With(new RenderControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(11))
            .With(new RenderControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(15));

        Assert.Equal(NodaTime.Duration.FromSeconds(6), Instant.FromUnixTimeSeconds(15) - running.Started);
        Assert.True(running.PausedAt.IsNone);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void APassLimitCannotFinishALockedOrEmptyFrameAndOnlyACaptureCanFinishWithoutALimit(bool capture) {
        RenderProgress empty = Running(capture, Some(4));
        RenderProgress locked = (empty with { Frame = Some(1u) }).With(new RenderControl.Lock(Locked: true), s_start);
        RenderProgress finished = locked.With(new RenderControl.Lock(Locked: false), s_start);

        Assert.False(empty.Completed);
        Assert.False(locked.Completed);
        Assert.True(finished.Completed);
        Assert.Equal(Some(1d), finished.Share);
        Assert.False(finished.With(new RenderControl.Limit(Some(6)), s_start).Completed);
        Assert.Equal(capture, finished.With(new RenderControl.Limit(None), s_start).Completed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ConvergenceFinishesAnyUnlockedFrameWithoutALimitAndReadsAsFullProgress(bool capture) {
        RenderProgress converged = Running(capture, None).Passed(new PassOutcome.Converged(), 1u);

        Assert.True(converged.Completed);
        Assert.True((converged with { Limit = Some(9) }).Completed);
        Assert.Equal(Some(1d), converged.Share);
        Assert.False(converged.With(new RenderControl.Lock(Locked: true), s_start).Completed);
    }

    [Fact]
    public void AChangeStartsThePassesAgainUnderThePictureAlreadyShownAndEndsAPause() {
        RenderProgress shown = Running(capture: false, Some(4)).Passed(new PassOutcome.Refined(), 7u).With(new RenderControl.Pause(Paused: true), s_start);
        RenderProgress changed = shown.Changed(s_start);
        Assert.Equal((0, Some(7u), true), (changed.Pass, changed.Frame, changed.PausedAt.IsNone));
        Assert.False(changed.Completed);
        Assert.True(shown.Resized(new System.Drawing.Size(4, 4), s_start).Frame.IsNone);
    }

    [Fact]
    public void AFailedCaptureStillEndsTheWaitForIt() => Assert.True((new RenderProgress(new System.Drawing.Size(3, 2), s_start, 0, None, ForCapture: true) { Failed = true }).Completed);
}
