using System.IO.Pipelines;
using System.Net;
using NodaTime;

namespace Rasm.Data.Remote;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Connection(RemoteAddress address, HttpClient client) {
    private static readonly StreamPipeReaderOptions s_reader = new(leaveOpen: true);

    internal Uri Endpoint => address.Endpoint;

    internal RemoteCatalog Catalog => address.Catalog;

    internal IO<StoreInterpreter> Open(IO<Instant> now)
        => Posted(Sent(new Frame.Hello(Frame.Protocol)), static answer => answer.Expect<Frame.Welcome>())
            .Map(StoreInterpreter (welcome) => new RemoteInterpreter(
                now, this, welcome.Capabilities & RemoteCatalog.Forwarded, welcome.Types.ToFrozenSet(StringComparer.Ordinal)));

    internal void Close() {
        if (address.Client.IsNone)
            client.Dispose();
    }

    internal IO<HttpResponseMessage> Sent(HttpContent content)
        => (from request in use(() => new HttpRequestMessage(HttpMethod.Post, Endpoint) {
            Content = content,
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
        })
            from authenticated in address.Authenticate.Traverse(authenticate => authenticate(request)).As()
            from response in use(IO.liftAsync(env => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token)))
                .Bind(reply => IO.lift(Accepted(reply)))
                .BracketFail()
            select response)
            .Bracket()
            .MapFail(Refused);

    private Fin<HttpResponseMessage> Accepted(HttpResponseMessage response)
        => (response.StatusCode, response.IsSuccessStatusCode) switch {
            (_, true) => response,
            (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => Fault.Of(DataReason.AccessDenied, (Endpoint, response.StatusCode)),
            (HttpStatusCode.TooManyRequests, _) => Fault.Of(DataReason.Throttled, (Endpoint, response.StatusCode, response.Headers.RetryAfter)),
            (HttpStatusCode.RequestTimeout or >= HttpStatusCode.InternalServerError, _)
                => Fault.Of(DataReason.Unavailable, (Endpoint, response.StatusCode, response.Headers.RetryAfter)),
            _ => Fault.Of(DataReason.Invalid, (Endpoint, response.StatusCode)),
        };

    internal IO<HttpResponseMessage> Sent(Frame frame)
        => IO.lift(env => Frame.Serializer.Serialize(in frame, env.Token))
            .MapFail(Refused)
            .Bind(bytes => Sent(new ReadOnlyMemoryContent(bytes) { Headers = { ContentType = Frame.Media } }));

    internal IO<(T Reply, PipeReader Body)> Opened<T>(HttpResponseMessage response, Func<Frame, Fin<T>> decode)
        => (from body in use(
                IO.liftAsync(env => response.Content.ReadAsStreamAsync(env.Token)).Map(static stream => PipeReader.Create(stream, s_reader)),
                static reader => IO.liftVAsync(() => reader.CompleteAsync().ToUnit()))
            from first in Frame.Read(body)
            from reply in IO.lift(decode(first))
            select (Reply: reply, Body: body))
            .BracketFail()
            .MapFail(Refused);

    internal IO<T> Posted<T>(IO<HttpResponseMessage> sent, Func<Frame, Fin<T>> decode)
        => (from response in use(sent)
            from opened in use(Opened(response, decode), static held => IO.liftVAsync(() => held.Body.CompleteAsync().ToUnit()))
            select opened.Reply).Bracket();

    internal Error Refused(Error error)
        => (error.Exception.Bind(Unwrapped)
                || ((error.Is(Errors.TimedOut) ? Some(DataReason.Unavailable) : None) || error.Exception.Bind(Refusal.Transport))
                    .Map<Error>(reason => Fault.Of(reason, Endpoint, inner: error)))
            .IfNone(error);

    private static Option<Error> Unwrapped(Exception thrown)
        => thrown switch {
            ErrorException raised => Some(raised.ToError()),
            { InnerException: { } inner } => Unwrapped(inner),
            _ => None,
        };
}

internal sealed class FramesContent(Func<PipeWriter, IO<bool>> send) : HttpContent {
    private static readonly StreamPipeWriterOptions s_writer = new(leaveOpen: true);

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
        => IO.lift(() => PipeWriter.Create(stream, s_writer))
            .Bind(writer => Frame.Completed(writer, send(writer)))
            .RunAsync(cancellationToken)
            .AsTask();

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }
}
