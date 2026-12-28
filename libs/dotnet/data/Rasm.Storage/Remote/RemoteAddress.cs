using System.IO.Pipelines;
using System.Net;
using System.Threading.Channels;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage.Remote;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RemoteLimits(
    int MaxFrameBytes = 16 * 1024 * 1024,
    int MaxChunkBytes = 256 * 1024,
    int MaxBatchCommands = 1024,
    int MaxFilterNodes = 256,
    int MaxFilterDepth = 32,
    int MaxInValues = 1024) {
    public static RemoteLimits Default { get; } = new();

    internal int ChunkBytes => int.Min(int.Min(MaxChunkBytes, MaxFrameBytes - Frame.ChunkEnvelopeBytes), (int)PipeOptions.Default.PauseWriterThreshold);

    internal RemoteLimits SendingTo(RemoteLimits receiver)
        => new(
            int.Min(MaxFrameBytes, receiver.MaxFrameBytes),
            int.Min(MaxChunkBytes, receiver.MaxChunkBytes),
            int.Min(MaxBatchCommands, receiver.MaxBatchCommands),
            int.Min(MaxFilterNodes, receiver.MaxFilterNodes),
            int.Min(MaxFilterDepth, receiver.MaxFilterDepth),
            int.Min(MaxInValues, receiver.MaxInValues));

    internal Fin<RemoteLimits> Validated()
        => Fault.Unless(
            MaxFrameBytes >= 1024
                && MaxChunkBytes >= 1
                && MaxBatchCommands >= 1
                && MaxFilterNodes >= 1
                && MaxFilterDepth >= 1
                && MaxInValues >= 1,
            StorageReason.Invalid,
            this).Map(_ => this);
}

public sealed record RemoteAddress(
    Uri Endpoint,
    RemoteCatalog Catalog,
    Option<HttpClient> Client = default,
    Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default,
    Option<RemoteLimits> Limits = default) : StoreAddress {
    private static readonly HttpClient s_client = new(new SocketsHttpHandler {
        EnableMultipleHttp2Connections = true,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        KeepAlivePingDelay = TimeSpan.FromMinutes(1),
        AllowAutoRedirect = false,
        UseCookies = false,
    }) {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    public Option<TimeSpan> RequestTimeout { get; init; }

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(Limits.IfNone(RemoteLimits.Default).Validated()
                .Bind(limits => Fault.Unless(RequestTimeout.ForAll(static deadline => deadline > TimeSpan.Zero && deadline.TotalMilliseconds < uint.MaxValue), StorageReason.Invalid, RequestTimeout)
                    .Map(_ => limits)))
            .Bind(limits => new Connection(this, Client.IfNone(s_client), limits, now).Open());
}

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

    internal IO<T> Post<T>(Frame frame, RemoteLimits sending, Func<Frame, Fin<T>> decode, bool writes = false) {
        return writes
            ? IO.liftVAsync(async env => {
                WriteProgress<T> progress = new();
                try {
                    return await Posted(progress.Dispatched, reply => decode(reply).Map(progress.Accepted)).RunAsync(env).ConfigureAwait(false);
                } catch (Exception thrown) {
                    throw progress.Failure(thrown, (Endpoint, Frame: frame.GetType())).ToErrorException();
                }
            })
            : Posted(dispatched: null, decode);

        IO<T> Posted(Action? dispatched, Func<Frame, Fin<T>> receive)
            => Timed(Send(frame, sending, dispatched).Using(response => Finished(response.Body, receive), static response => IO.lift(response.Dispose)));
    }

    internal IO<T> Opened<T>(Frame.Open frame, RemoteLimits sending, Func<Response, Frame, IO<T>> decode, Func<T, bool> transferred)
        => Timed(Send(frame, sending).Using(
            response => Frame.Read(response.Body, Receiving).Bind(first => decode(response, first)),
            (response, result) => result.Match(Succ: transferred, Fail: static _ => false) ? unitIO : IO.lift(response.Dispose)));

    internal IO<T> Upload<T>(Frame.Open frame, RemoteLimits sending, Func<PipeWriter, IO<bool>> write, Func<Frame, Fin<T>> decode)
        => Timed(cancelToken.Bind(token => IO.lift(() => new UploadContent(frame, sending, write, token)).Using(
            content => Send(content).Using(response => Finished(response.Body, decode), static response => IO.lift(response.Dispose)),
            static (content, outcome) => content.Finished(outcome.IsSucc))));

    private IO<T> Finished<T>(PipeReader body, Func<Frame, Fin<T>> decode)
        => from first in Frame.Read(body, Receiving)
           from result in IO.lift(decode(first))
           from ended in Frame.Ended(body)
           select result;

    private IO<Response> Send(Frame frame, RemoteLimits sending, Action? dispatched = null)
        => IO.liftVAsync(async env => {
            using FrameBuffer buffer = new(sending.MaxFrameBytes);
            using ReadOnlyMemoryContent content = new(buffer.Encode(frame, env.Token));
            return await Send(content, dispatched).RunAsync(env).ConfigureAwait(false);
        });

    private IO<Response> Send(HttpContent content, Action? dispatched = null)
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
                dispatched?.Invoke();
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

internal sealed class WriteProgress<T> {
    private readonly Atom<(Option<Error> Producer, bool Dispatched, Option<T> Reply)> _progress = Atom((Option<Error>.None, false, Option<T>.None));

    internal void Dispatched() => ignore(_progress.Swap(static state => state with { Dispatched = true }));

    internal T Accepted(T value) {
        _ = _progress.Swap(state => state with { Reply = Some(value) });
        return value;
    }

    internal void ProducerFailed(Error error) => ignore(_progress.Swap(state => state with { Producer = state.Producer || Some(error) }));

    internal Error Failure(Exception thrown, object subject) {
        (Option<Error> producer, bool dispatched, Option<T> reply) = _progress.Value;
        Error cause = producer.IfNone(thrown is ErrorException raised ? raised.ToError() : Error.New(thrown));
        return reply.Match<Error>(
            Some: confirmed => new StorageFailure(WriteDisposition.Committed, confirmed, cause),
            None: () => new StorageFailure(dispatched ? WriteDisposition.Unknown : WriteDisposition.NotStarted, subject, cause));
    }
}

file sealed class UploadContent(Frame.Open frame, RemoteLimits limits, Func<PipeWriter, IO<bool>> write, CancellationToken token) : HttpContent {
    private static readonly StreamPipeWriterOptions s_writer = new(leaveOpen: true);
    private readonly Channel<bool> _completion = Channel.CreateUnbounded<bool>(new UnboundedChannelOptions { SingleReader = true, SingleWriter = true });
    private readonly CancellationTokenSource _abort = new();
    private int _started;

    internal IO<Unit> Finished(bool accepted)
        => IO.liftVAsync(async () => {
            Dispose();
            using (_abort) {
                bool written;
                try {
                    if (!accepted)
                        await _abort.CancelAsync().ConfigureAwait(false);
                } finally {
                    written = await _completion.Reader.ReadAsync(CancellationToken.None).ConfigureAwait(false);
                }

                return !accepted || written ? unit : Fault.Of(StorageReason.Unavailable, nameof(Frame.UploadCommitted)).Throw<Unit>();
            }
        });

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken) {
        if (Interlocked.Exchange(ref _started, 1) is not 0)
            throw Fault.Of(StorageReason.Unavailable, nameof(UploadContent)).ToErrorException();

        bool written = false;
        try {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, cancellationToken, _abort.Token);
            written = await IO.lift(() => PipeWriter.Create(stream, s_writer))
                .Using(writer => frame.Written(writer, limits).Bind(open => open ? write(writer) : IO.pure(value: false)),
                    static (writer, result) => IO.liftVAsync(() => writer.CompleteAsync(result.Match<Exception?>(
                        Succ: static _ => null, Fail: static error => error.ToException())).ToUnit()))
                .RunAsync(linked.Token).ConfigureAwait(false);
        } finally {
            _ = _completion.Writer.TryWrite(written);
        }
    }

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }

    protected override void Dispose(bool disposing) {
        if (disposing && Interlocked.Exchange(ref _started, 1) is 0)
            _ = _completion.Writer.TryWrite(item: false);

        base.Dispose(disposing);
    }
}
