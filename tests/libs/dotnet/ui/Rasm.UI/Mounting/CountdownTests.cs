using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Mounting;
using Xunit;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CountdownTests {

    [Fact]
    public void CountdownHeldPausesAndResumesAndTimersDueTracksFakeTimeProvider() {
        FakeTimeProvider clock = new(new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero));
        NodaTime.Duration start = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);

        Countdown running = Countdown.Started(NodaTime.Duration.FromMilliseconds(200), start);
        Assert.Equal(Some(start + NodaTime.Duration.FromMilliseconds(200)), running.Deadline);

        clock.Advance(TimeSpan.FromMilliseconds(80));
        NodaTime.Duration t80 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(running.Elapsed(t80));

        Countdown paused = running.Held(held: true, t80);
        Assert.True(paused.Deadline.IsNone);
        Assert.Equal(NodaTime.Duration.FromMilliseconds(120), paused.Left);

        clock.Advance(TimeSpan.FromMilliseconds(500));
        NodaTime.Duration t580 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.False(paused.Elapsed(t580));

        Countdown resumed = paused.Held(held: false, t580);
        Assert.Equal(Some(t580 + NodaTime.Duration.FromMilliseconds(120)), resumed.Deadline);

        Timers timers = Timers.Idle with {
            Expiries = HashMap((Seq<Key>(new Key.Named("a")), resumed)),
            Hovers = HashMap((Seq<Key>(new Key.Named("b")), Countdown.Started(NodaTime.Duration.FromMilliseconds(50), t580))),
        };
        Assert.Equal(Some(t580 + NodaTime.Duration.FromMilliseconds(50)), timers.Due);

        clock.Advance(TimeSpan.FromMilliseconds(120));
        NodaTime.Duration t700 = NodaTime.Duration.FromTicks(clock.GetUtcNow().Ticks);
        Assert.True(resumed.Elapsed(t700));
    }
}
