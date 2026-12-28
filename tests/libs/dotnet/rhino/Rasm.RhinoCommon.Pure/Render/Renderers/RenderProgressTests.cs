using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Render.Renderers;
using Xunit;

namespace Rasm.RhinoCommon.Render.Pure.Tests.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderProgressTests {
    private static RenderProgress Opened(int pass, Option<int> limit, bool forCapture = true) => new(new Size(3, 2), At(0), pass, limit, forCapture);

    private static Instant At(int seconds) => Instant.FromUnixTimeSeconds(seconds);

    [Fact]
    public void PausingTwiceAndResumingTwiceExcludesTheEntirePauseExactlyOnce() {
        RenderProgress opened = Opened(pass: 3, limit: Some(4));
        RenderControl paused = opened.Control with { Paused = true };
        RenderProgress running = opened.With(paused, At(2)).With(paused, At(5)).With(opened.Control, At(11)).With(opened.Control, At(15));

        Assert.Equal((At(9), Option<Instant>.None), (running.Started, running.PausedAt));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void APassLimitCannotFinishALockedOrEmptyFrameAndOnlyACaptureCanFinishWithoutALimit(bool capture) {
        RenderProgress empty = Opened(pass: 5, limit: Some(4), capture);
        RenderProgress locked = (empty with { Frame = Some(1u) }).With(empty.Control with { Locked = true }, At(0));
        RenderProgress finished = locked.With(empty.Control, At(0));

        Assert.False(empty.Completed);
        Assert.False(locked.Completed);
        Assert.True(finished.Completed);
        Assert.Equal(Some(1d), finished.Share);
        Assert.False(finished.With(empty.Control with { Limit = Some(6) }, At(0)).Completed);
        Assert.Equal(capture, finished.With(empty.Control with { Limit = None }, At(0)).Completed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ConvergenceFinishesAnyUnlockedFrameWithoutALimitAndReadsAsFullProgress(bool capture) {
        RenderProgress empty = Opened(pass: 2, limit: None, capture) with { Done = Some(1d) };
        RenderProgress converged = empty with { Frame = Some(1u) };

        Assert.False(empty.Completed);
        Assert.True(converged.Completed);
        Assert.True((converged with { Limit = Some(9) }).Completed);
        Assert.Equal(Some(1d), converged.Share);
        Assert.False(converged.With(converged.Control with { Locked = true }, At(0)).Completed);
    }
}
