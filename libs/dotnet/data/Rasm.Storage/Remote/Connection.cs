using System.IO.Pipelines;
using System.Net;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage.Remote;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Connection(RemoteAddress address, HttpClient client, RemoteLimits limits, IO<Instant> now) {
    private static readonly StreamPipeReaderOptions s_reader = new(leaveOpen: true);

    internal Uri Endpoint => address.Endpoint;

    internal RemoteCatalog Catalog => address.Catalog;

    internal RemoteLimits Receiving => limits;

    internal IO<StoreInterpreter> Open()
        => Post(new Frame.Hello(Frame.Protocol, Frame.SupportedFeatures, Receiving), Receiving, static answer => answer.Expect<Frame.Welcome>())
            .Bind(welcome => IO.lift((welcome.Receiving ?? RemoteLimits.Default).Validated()).Map(StoreInterpreter (peer) => new RemoteInterpreter(
                now,
                this,
                welcome.Capabilities & RemoteCatalog.Forwarded,
                welcome.Types.ToFrozenSet(StringComparer.Ordinal),
                welcome.Features & Frame.SupportedFeatures,
                Receiving.SendingTo(peer))));

    internal IO<T> Post<T>(Frame frame, RemoteLimits sending, Func<Frame, Fin<T>> decode)
        => Timed(Send(frame, sending).Using(response => Finished(response.Body, decode), static response => IO.lift(response.Dispose)));

    internal IO<(Response Response, T Reply)> Opened<T>(Frame.Open frame, RemoteLimits sending, Func<Frame, Fin<T>> decode)
        => Timed(Send(frame, sending).Transferring(
            response => Frame.Read(response.Body, Receiving).Bind(first => IO.lift(decode(first))).Map(reply => (response, reply)),
            static response => IO.lift(response.Dispose)));

    internal IO<T> Upload<T>(Frame.Open frame, RemoteLimits sending, Func<PipeWriter, IO<bool>> write, Func<Frame, Fin<T>> decode)
        => Timed(cancelToken.Bind(token => IO.lift(() => new UploadContent(frame, sending, write, token)).Using(
            content => Send(content).Using(response => Finished(response.Body, decode), static response => IO.lift(response.Dispose)),
            static (content, outcome) => content.Finished(outcome.IsSucc))));

    private IO<T> Finished<T>(PipeReader body, Func<Frame, Fin<T>> decode)
        => from first in Frame.Read(body, Receiving)
           from result in IO.lift(decode(first))
           from ended in Frame.Ended(body)
           select result;

    private IO<Response> Send(Frame frame, RemoteLimits sending)
        => IO.liftVAsync(async env => {
            using FrameBuffer buffer = new(sending.MaxFrameBytes);
            using ReadOnlyMemoryContent content = new(buffer.Encode(frame, env.Token));
            return await Send(content).RunAsync(env).ConfigureAwait(false);
        });

    private IO<Response> Send(HttpContent content)
        => IO.liftVAsync(async env => {
            using HttpRequestMessage request = new(HttpMethod.Post, Endpoint) {
                Content = content,
                Version = HttpVersion.Version20,
                VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
            };
            content.Headers.ContentType = Frame.Media;
            _ = await address.Authenticate.Traverse(authenticate => authenticate(request)).As().RunAsync(env).ConfigureAwait(false);
            HttpResponseMessage response;
            try {
                response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token).ConfigureAwait(false);
            } catch (OperationCanceledException error) when (!env.Token.IsCancellationRequested && error.InnerException is TimeoutException) {
                throw Fault.Of(StorageReason.TimedOut, Endpoint, inner: Error.New(error.InnerException)).ToErrorException();
            }

            try {
                _ = await Accepted(response).RunAsync(env).ConfigureAwait(false);
                Stream body = await response.Content.ReadAsStreamAsync(env.Token).ConfigureAwait(false);
                return new Response(response, PipeReader.Create(body, s_reader));
            } catch {
                response.Dispose();
                throw;
            }
        });

    private IO<Unit> Accepted(HttpResponseMessage response)
        => (response.StatusCode, response.IsSuccessStatusCode) switch {
            (_, true) => unitIO,
            (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => IO.fail<Unit>(Fault.Of(StorageReason.AccessDenied, (Endpoint, response.StatusCode))),
            (HttpStatusCode.TooManyRequests, _) => Retriable(response, StorageReason.Throttled),
            (HttpStatusCode.RequestTimeout or >= HttpStatusCode.InternalServerError, _) => Retriable(response, StorageReason.Unavailable),
            _ => IO.fail<Unit>(Fault.Of(StorageReason.Invalid, (Endpoint, response.StatusCode))),
        };

    private IO<Unit> Retriable(HttpResponseMessage response, StorageReason reason)
        => (response.Headers.RetryAfter switch {
            { Delta: { } delta } => IO.pure(NodaTime.Duration.FromTimeSpan(delta)),
            { Date: { } date } => now.Map(at => Instant.FromDateTimeOffset(date) - at),
            _ => IO.pure(NodaTime.Duration.Zero),
        }).Bind(delay => IO.fail<Unit>(reason.WithRetryAfter((Endpoint, response.StatusCode), delay)));

    private IO<T> Timed<T>(IO<T> exchange)
        => address.RequestTimeout.Fold(exchange, (request, timeout) => IO.liftVAsync(async env => {
            using EnvIO deadline = env.LocalCancelWithTimeout(timeout);
            try {
                return await request.RunAsync(deadline).ConfigureAwait(false);
            } catch (OperationCanceledException error) when (deadline.Token.IsCancellationRequested && !env.Token.IsCancellationRequested) {
                throw Fault.Of(StorageReason.TimedOut, Endpoint, inner: Error.New(error)).ToErrorException();
            } catch (ErrorException error) when (deadline.Token.IsCancellationRequested && !env.Token.IsCancellationRequested && StorageReason.IsCancelled(error.ToError())) {
                throw Fault.Of(StorageReason.TimedOut, Endpoint, inner: error.ToError()).ToErrorException();
            }
        })).MapFail(Refused);

    internal Error Refused(Error error)
        => Error.Many(Refusal.Unwrap(error).FoldM(leaf => Seq(leaf.IsType<Fault<StorageReason>>()
            ? leaf
            : (leaf.Is(Errors.TimedOut) ? Some(StorageReason.TimedOut) : leaf.Exception.Bind(Refusal.Transport))
                .Map<Error>(reason => Fault.Of(reason, Endpoint, inner: leaf))
                .IfNone(leaf))).As());
}

internal sealed class Response(HttpResponseMessage message, PipeReader body) : IDisposable {
    internal PipeReader Body => body;

    public void Dispose() {
        try {
            body.Complete();
        } finally {
            message.Dispose();
        }
    }
}

file sealed class UploadContent(Frame.Open frame, RemoteLimits limits, Func<PipeWriter, IO<bool>> write, CancellationToken token) : HttpContent {
    private static readonly StreamPipeWriterOptions s_writer = new(leaveOpen: true);
    private readonly SemaphoreSlim _completed = new(initialCount: 0, maxCount: 1);
    private readonly CancellationTokenSource _abort = new();
    private int _started;
    private bool _committed;

    internal IO<Unit> Finished(bool accepted)
        => IO.liftVAsync(async () => {
            Dispose();
            try {
                bool committed = await FinishAsync(accepted).WaitAsync(token).ConfigureAwait(false);
                return !accepted || committed ? unit : Fault.Of(StorageReason.Unavailable, nameof(Frame.UploadCommitted)).Throw<Unit>();
            } catch (OperationCanceledException) when (!accepted && token.IsCancellationRequested) {
                return unit;
            }
        });

    private async Task<bool> FinishAsync(bool accepted) {
        using (_abort)
        using (_completed)
            await Task.WhenAll(accepted ? Task.CompletedTask : _abort.CancelAsync(), _completed.WaitAsync()).ConfigureAwait(false);

        return _committed;
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken) {
        if (Interlocked.Exchange(ref _started, 1) is not 0)
            throw Fault.Of(StorageReason.Unavailable, nameof(UploadContent)).ToErrorException();

        try {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, cancellationToken, _abort.Token);
            PipeWriter writer = PipeWriter.Create(stream, s_writer);
            _committed = await Frame.Completed(writer, frame.Written(writer, limits).Bind(open => open ? write(writer) : IO.pure(value: false)))
                .RunAsync(linked.Token).ConfigureAwait(false);
        } finally {
            _ = _completed.Release();
        }
    }

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }

    protected override void Dispose(bool disposing) {
        if (disposing && Interlocked.Exchange(ref _started, 1) is 0)
            _ = _completed.Release();

        base.Dispose(disposing);
    }
}
