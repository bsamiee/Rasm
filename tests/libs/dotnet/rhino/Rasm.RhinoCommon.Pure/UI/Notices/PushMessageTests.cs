using System.Net;
using System.Net.Http.Headers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Notices;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.UI.Notices;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PushMessageTests {
    private static readonly PushTopic s_topic = new(new Uri("https://push.example"), "studio");
    private static readonly PushMessage s_message = new("Finished", "3 of 3 ready");

    [Fact]
    public async Task ABusyServerIsAskedAgainOnlyAfterTheWaitItNames() {
        Skipping clock = new();
        Atom<Seq<TimeSpan>> asked = Atom(Seq<TimeSpan>());
        using HttpClient client = new(new Server(() => asked.Swap(times => times.Add(clock.Elapsed)).Count is 1 ? Busy(HttpStatusCode.TooManyRequests) : new HttpResponseMessage(HttpStatusCode.OK)));

        _ = await s_topic.Send(s_message, clock, client).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Seq(TimeSpan.Zero, TimeSpan.FromSeconds(20)), asked.Value);
    }

    [Fact]
    public async Task AServerThatStaysBusyIsGivenUpWithinTheMinuteAndARefusalAtOnce() {
        (Error Reason, int Sent) busy = await RefusedAsync(HttpStatusCode.ServiceUnavailable);
        (Error Reason, int Sent) refused = await RefusedAsync(HttpStatusCode.Forbidden);

        Assert.Equal((3, 1), (busy.Sent, refused.Sent));
        Assert.True(busy.Reason.Only(RhinoReason.Declined));
        Assert.True(refused.Reason.Only(RhinoReason.Declined));
    }

    // --- [FIXTURES]

    private static async Task<(Error Reason, int Sent)> RefusedAsync(HttpStatusCode status) {
        Atom<int> sent = Atom(0);
        using HttpClient client = new(new Server(() => {
            _ = sent.Swap(static count => count + 1);
            return Busy(status);
        }));
        Fin<Unit> result = await s_topic.Send(s_message, new Skipping(), client).Try().runFin.As().RunAsync(TestContext.Current.CancellationToken);
        return (result.Match(Succ: static _ => Errors.None, Fail: static error => error), sent.Value);
    }

    private static HttpResponseMessage Busy(HttpStatusCode status) => new(status) { Headers = { RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(20)) } };

    private sealed class Server(Func<HttpResponseMessage> answer) : HttpMessageHandler {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) => Task.FromResult(answer());
    }

    private sealed class Skipping : TimeProvider {
        private long _ticks;

        internal TimeSpan Elapsed => TimeSpan.FromTicks(Interlocked.Read(ref _ticks));

        public override long TimestampFrequency => TimeSpan.TicksPerSecond;

        public override long GetTimestamp() => Interlocked.Read(ref _ticks);

        public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch + Elapsed;

        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period) {
            _ = Interlocked.Add(ref _ticks, dueTime.Ticks);
            return TimeProvider.System.CreateTimer(callback, state, TimeSpan.Zero, period);
        }
    }
}
