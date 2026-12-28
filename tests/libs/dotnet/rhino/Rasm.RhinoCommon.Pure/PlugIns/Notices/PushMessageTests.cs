using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Microsoft.Extensions.Time.Testing;
using Rasm.RhinoCommon.PlugIns.Notices;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.PlugIns.Notices;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PushMessageTests {
    private sealed record Sent(HttpMethod Method, string? Target, string? MediaType, HttpRequestHeaders Headers, byte[] Body);

    private sealed class Server(Func<Sent, HttpResponseMessage> answer) : HttpMessageHandler {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            HttpContent content = Assert.IsType<HttpContent>(request.Content, exactMatch: false);
            return answer(new Sent(request.Method, request.RequestUri?.PathAndQuery, content.Headers.ContentType?.MediaType, request.Headers,
                await content.ReadAsByteArrayAsync(cancellationToken)));
        }
    }

    private sealed class SkippingClock : FakeTimeProvider {
        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period) {
            ITimer timer = base.CreateTimer(callback, state, dueTime, period);
            Advance(dueTime);
            return timer;
        }
    }

    [Fact]
    public async Task AttachingAPictureMovesTheTextToTheMessageHeaderAndLeavesThePictureIntact() {
        CancellationToken token = TestContext.Current.CancellationToken;
        byte[] picture = [0xFF, 0xD8, 0xFF, 0xD9];
        Atom<Seq<Sent>> received = Atom(Seq<Sent>());
        using HttpClient client = new(new Server(sent => {
            _ = received.Swap(held => held.Add(sent));
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));
        PushTopic topic = new(new Uri("https://push.example"), "Courtyard/A #2");
        PushMessage ready = new("Finished", "3 of 3\nready") { Tags = ["warning", "x"] };

        await topic.Send(ready, TimeProvider.System, client).RunAsync(token);
        await topic.Send(ready with { Attachment = Some(new PushAttachment("Courtyard.jpg", "image/jpeg", picture)) }, TimeProvider.System, client).RunAsync(token);

        Assert.Collection(received.Value,
            static text => Assert.Equal((HttpMethod.Post, "text/plain", "3 of 3\nready"), (text.Method, text.MediaType, Encoding.UTF8.GetString(text.Body))),
            attached => {
                Assert.Equal((HttpMethod.Put, "image/jpeg", "Courtyard.jpg", "3 of 3 ready"),
                    (attached.Method, attached.MediaType, Assert.Single(attached.Headers.GetValues("Filename")), Assert.Single(attached.Headers.GetValues("Message"))));
                Assert.Equal(picture, attached.Body);
            });
        Assert.All(received.Value, static sent => Assert.Equal(("/Courtyard%2FA%20%232", "Finished", "3", "warning,x"),
            (sent.Target, Assert.Single(sent.Headers.GetValues("Title")), Assert.Single(sent.Headers.GetValues("Priority")), Assert.Single(sent.Headers.GetValues("Tags")))));
    }

    [Fact]
    public async Task ABusyServerIsAskedAgainOnlyAfterTheWaitItNames() {
        SkippingClock clock = new();
        Atom<Seq<TimeSpan>> asked = Atom(Seq<TimeSpan>());
        using HttpClient client = new(new Server(_ => new HttpResponseMessage(
            asked.Swap(times => times.Add(clock.GetUtcNow() - clock.Start)).Count is 1 ? HttpStatusCode.TooManyRequests : HttpStatusCode.OK) {
            Headers = { RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(20)) },
        }));

        await new PushTopic(new Uri("https://push.example"), "studio").Send(new PushMessage("Finished", "3 of 3 ready"), clock, client).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Seq(TimeSpan.Zero, TimeSpan.FromSeconds(20)), asked.Value);
    }
}
