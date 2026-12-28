using System.Net;
using System.Net.Http.Headers;
using Microsoft.Extensions.Time.Testing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.UI.Notices;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PushMessageTests {
    private sealed class Server(Func<HttpResponseMessage> answer) : HttpMessageHandler {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) => Task.FromResult(answer());
    }

    private sealed class SkippingClock : FakeTimeProvider {
        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period) {
            ITimer timer = base.CreateTimer(callback, state, dueTime, period);
            Advance(dueTime);
            return timer;
        }
    }

    private static async Task<(Fin<Unit> Result, Seq<TimeSpan> Asked)> SentAsync(Func<int, HttpStatusCode> answer) {
        SkippingClock clock = new();
        Atom<Seq<TimeSpan>> asked = Atom(Seq<TimeSpan>());
        using HttpClient client = new(new Server(() => new HttpResponseMessage(answer(asked.Swap(times => times.Add(clock.GetUtcNow() - clock.Start)).Count)) {
            Headers = { RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(20)) },
        }));
        Fin<Unit> result = await Expect.RunSafeAsync(new PushTopic(new Uri("https://push.example"), "studio").Send(new PushMessage("Finished", "3 of 3 ready"), clock, client));
        return (result, asked.Value);
    }

    [Fact]
    public async Task ABusyServerIsAskedAgainOnlyAfterTheWaitItNames() {
        (Fin<Unit> result, Seq<TimeSpan> asked) = await SentAsync(static attempt => attempt is 1 ? HttpStatusCode.TooManyRequests : HttpStatusCode.OK);

        Assert.True(result.IsSucc);
        Assert.Equal(Seq(TimeSpan.Zero, TimeSpan.FromSeconds(20)), asked);
    }

    [Theory]
    [InlineData(HttpStatusCode.ServiceUnavailable, 3)]
    [InlineData(HttpStatusCode.Forbidden, 1)]
    public async Task AServerThatStaysBusyIsGivenUpWithinTheMinuteAndARefusalAtOnce(HttpStatusCode status, int sent) {
        (Fin<Unit> result, Seq<TimeSpan> asked) = await SentAsync(_ => status);

        Expect.FailedReason(result, RhinoReason.Declined);
        Assert.Equal(sent, asked.Count);
    }

    [Fact]
    public async Task AnAttachmentIsTheBodyWithItsTextInAHeaderAndTextAloneIsTheBody() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Uri address = new("https://push.example/studio");
        byte[] picture = [0xFF, 0xD8, 0xFF, 0xD9];
        PushMessage ready = new("Finished", "3 of 3\nready") { Priority = PushPriority.High, Tags = ["warning", "x"] };
        using HttpRequestMessage text = ready.To(address);
        using HttpRequestMessage attached = (ready with { Attachment = Some(new PushAttachment("Courtyard.jpg", "image/jpeg", picture)) }).To(address);

        Assert.Equal((HttpMethod.Post, "3 of 3\nready"), (text.Method, await Assert.IsType<HttpContent>(text.Content, exactMatch: false).ReadAsStringAsync(token)));
        Assert.Equal((HttpMethod.Put, "Courtyard.jpg", "3 of 3 ready"),
            (attached.Method, Assert.Single(attached.Headers.GetValues("Filename")), Assert.Single(attached.Headers.GetValues("Message"))));
        Assert.Equal(picture, await Assert.IsType<HttpContent>(attached.Content, exactMatch: false).ReadAsByteArrayAsync(token));
        Assert.All([text, attached], static request => Assert.Equal(("Finished", "4", "warning,x"),
            (Assert.Single(request.Headers.GetValues("Title")), Assert.Single(request.Headers.GetValues("Priority")), Assert.Single(request.Headers.GetValues("Tags")))));
    }
}
