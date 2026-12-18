using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Engines;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class RealtimeTests {
    [Fact]
    public Task PausingTwiceAndResumingTwiceExcludesTheEntirePauseExactlyOnce()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Size size = new(3, 2);
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Instant start = Instant.FromUnixTimeSeconds(0);
            RealtimeSession session = new(new RealtimeTarget(size, ForCapture: true, window), start, 3, Some(4));
            RealtimeSession running = session
                .With(new RealtimeControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(2))
                .With(new RealtimeControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(5))
                .With(new RealtimeControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(11))
                .With(new RealtimeControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(15));

            Assert.Equal(NodaTime.Duration.FromSeconds(6), Instant.FromUnixTimeSeconds(15) - running.Started);
            Assert.True(running.PausedAt.IsNone);
        }).OnMainThread);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task APassLimitCannotFinishALockedOrEmptyFrameAndOnlyACaptureCanFinishWithoutALimit(bool capture)
        => RhinoHost.RunAsync(IO.lift(() => {
            Size size = new(3, 2);
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Instant at = Instant.FromUnixTimeSeconds(0);
            RealtimeSession empty = new(new RealtimeTarget(size, capture, window), at, 5, Some(4));
            RealtimeSession locked = (empty with { Frame = Some(1u) }).With(new RealtimeControl.Lock(Locked: true), at);
            RealtimeSession finished = locked.With(new RealtimeControl.Lock(Locked: false), at);

            Assert.False(empty.Completed);
            Assert.False(locked.Completed);
            Assert.True(finished.Completed);
            Assert.Equal(Some(1d), finished.Progress);
            Assert.False(finished.With(new RealtimeControl.Limit(Some(6)), at).Completed);
            Assert.Equal(capture, finished.With(new RealtimeControl.Limit(None), at).Completed);
        }).OnMainThread);
}
