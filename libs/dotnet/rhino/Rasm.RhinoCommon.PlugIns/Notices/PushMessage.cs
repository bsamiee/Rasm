using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using NodaTime;

namespace Rasm.RhinoCommon.PlugIns.Notices;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PushPriority {
    None,
    Lowest,
    Low,
    Standard,
    High,
    Urgent,
}

public sealed record PushAttachment(string Filename, string MediaType, ReadOnlyMemory<byte> Content);

public sealed record PushMessage(string Title, string Text) {
    public PushPriority Priority { get; init; } = PushPriority.Standard;
    public Seq<string> Tags { get; init; }
    public Option<PushAttachment> Attachment { get; init; }

    internal HttpRequestMessage To(Uri address) {
        HttpRequestMessage request = Attachment.Match(
            Some: file => new HttpRequestMessage(HttpMethod.Put, address) {
                Content = new ReadOnlyMemoryContent(file.Content) { Headers = { ContentType = new MediaTypeHeaderValue(file.MediaType) } },
                Headers = { { "Filename", file.Filename }, { "Message", Text.ReplaceLineEndings(" ") } },
            },
            None: () => new HttpRequestMessage(HttpMethod.Post, address) { Content = new StringContent(Text, Encoding.UTF8) });
        request.Headers.Add("Title", Title.ReplaceLineEndings(" "));
        Conversions.Present(Priority is not PushPriority.None, Priority).Iter(priority => request.Headers.Add("Priority", ((int)priority).ToString(CultureInfo.InvariantCulture)));
        Conversions.Present(!Tags.IsEmpty, string.Join(',', Tags)).Iter(tags => request.Headers.Add("Tags", tags));
        return request;
    }
}

public sealed record PushTopic(Uri Server, string Name) {
    private static readonly HttpClient s_client = new(new SocketsHttpHandler { RequestHeaderEncodingSelector = static (_, _) => Encoding.UTF8 });

    public NodaTime.Duration Timeout { get; init; } = NodaTime.Duration.FromSeconds(10);
    public NodaTime.Duration Within { get; init; } = NodaTime.Duration.FromMinutes(1);
    public int Attempts { get; init; } = 6;

    // --- [DELIVERY]

    public IO<Unit> Send(PushMessage message, TimeProvider clock, Option<HttpClient> client = default)
        => from absolute in IO.lift(Fault.Unless(Server.IsAbsoluteUri, RhinoReason.Unqualified, Server))
           let address = new Uri(Server, Uri.EscapeDataString(Name))
           from start in IO.lift(clock.GetTimestamp)
           from sent in Monad.recur(1, attempt =>
               from answer in Answered(message, address, clock, client.IfNone(s_client))
               let wait = answer.Asked.IfNone(() => NodaTime.Duration.FromSeconds(double.Exp2(attempt - 1) * (0.5d + Random.Shared.NextDouble() / 2d)))
               let again = answer.Status is HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable
                   && attempt < Attempts && clock.GetElapsedTime(start).ToDuration() + wait < Within
               from accepted in IO.lift(Fault.Unless(answer.Accepted || again, RhinoReason.Declined, (Server, answer.Status)))
               from waited in when(again, IO.liftAsync(env => Task.Delay(wait.ToTimeSpan(), clock, env.Token).ToUnit())).As()
               select again ? Next.Loop<int, Unit>(attempt + 1) : Next.Done<int, Unit>(unit)).As()
           select sent;

    private IO<(HttpStatusCode Status, bool Accepted, Option<NodaTime.Duration> Asked)> Answered(PushMessage message, Uri address, TimeProvider clock, HttpClient client)
        => (from request in use(() => message.To(address))
            from response in use(IO.liftAsync(env => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token)))
            select (response.StatusCode, response.IsSuccessStatusCode, Asked(response.Headers.RetryAfter, clock.GetCurrentInstant()))).Bracket()
            .Timeout(Timeout.ToTimeSpan())
            .MapFail(error => error.Is(Errors.Cancelled) ? error : Fault.Of(RhinoReason.Unavailable, Server, inner: error));

    private static Option<NodaTime.Duration> Asked(RetryConditionHeaderValue? header, Instant now)
        => header switch {
            { Delta: { } delta } => Some(NodaTime.Duration.FromTimeSpan(delta)),
            { Date: { } date } => Some(NodaTime.Duration.Max(NodaTime.Duration.Zero, Instant.FromDateTimeOffset(date) - now)),
            _ => None,
        };
}
