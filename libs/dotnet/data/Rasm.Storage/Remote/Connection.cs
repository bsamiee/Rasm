using System.Buffers;
using System.IO.Pipelines;
using System.Net;
using System.Net.Http.Headers;
using System.Threading.Channels;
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
        => Posted(Sent(new Frame.Hello(Frame.Protocol, Frame.SupportedFeatures, Receiving)), static answer => answer.Expect<Frame.Welcome>())
            .Bind(welcome => IO.lift((welcome.Receiving ?? RemoteLimits.Default).Validated()).Map(StoreInterpreter (peer) => new RemoteInterpreter(
                now,
                this,
                welcome.Capabilities & RemoteCatalog.Forwarded,
                welcome.Types.ToFrozenSet(StringComparer.Ordinal),
                welcome.Features & Frame.SupportedFeatures,
                Receiving.SendingTo(peer))));

    internal IO<T> Upload<T>(Frame.Open frame, RemoteLimits sending, Func<PipeWriter, IO<bool>> write, Func<IO<HttpResponseMessage>, IO<T>> receive)
        => (from token in cancelToken
            from completed in IO.lift(static () => Channel.CreateBounded<Unit>(1))
            from content in use(() => new FramesContent(
                writer => frame.Written(writer, sending).Bind(open => iff(open, write(writer), IO.pure(value: false)).As()), completed.Writer))
            from result in receive(Sent(content))
                .Ensuring(outcome => IO.lift(content.Dispose).Bind(_ =>
                    unless(completed.Reader.Completion.IsCompletedSuccessfully || outcome.Match(Succ: static _ => false, Fail: StorageReason.IsCancelled),
                        IO.liftVAsync(() => completed.Reader.WaitToReadAsync(token)).Map(unit)).As()))
            select result).Bracket();

    private IO<HttpResponseMessage> Sent(FramesContent content)
        => (from request in use(() => new HttpRequestMessage(HttpMethod.Post, Endpoint) {
            Content = content,
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
        })
            from authenticated in address.Authenticate.Traverse(authenticate => authenticate(request)).As()
            from response in use(IO.liftAsync(env => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token)))
                .Bind(Accepted)
                .BracketFail()
            select response)
            .Bracket()
            .MapFail(Refused);

    private IO<HttpResponseMessage> Accepted(HttpResponseMessage response)
        => (response.StatusCode, response.IsSuccessStatusCode) switch {
            (_, true) => IO.pure(response),
            (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => IO.fail<HttpResponseMessage>(Fault.Of(StorageReason.AccessDenied, (Endpoint, response.StatusCode))),
            (HttpStatusCode.TooManyRequests, _) => RetryDelay(response.Headers.RetryAfter)
                .Bind(delay => IO.fail<HttpResponseMessage>(delay.Match(
                    Some: span => StorageReason.Throttled.WithRetryAfter((Endpoint, response.StatusCode), span),
                    None: () => Fault.Of(StorageReason.Throttled, (Endpoint, response.StatusCode))))),
            (HttpStatusCode.RequestTimeout or >= HttpStatusCode.InternalServerError, _) => RetryDelay(response.Headers.RetryAfter)
                .Bind(delay => IO.fail<HttpResponseMessage>(delay.Match(
                    Some: span => StorageReason.Unavailable.WithRetryAfter((Endpoint, response.StatusCode), span),
                    None: () => Fault.Of(StorageReason.Unavailable, (Endpoint, response.StatusCode))))),
            _ => IO.fail<HttpResponseMessage>(Fault.Of(StorageReason.Invalid, (Endpoint, response.StatusCode))),
        };

    private IO<Option<NodaTime.Duration>> RetryDelay(RetryConditionHeaderValue? header)
        => header switch {
            { Delta: { } delta } when delta > TimeSpan.Zero => IO.pure(Some(NodaTime.Duration.FromTimeSpan(delta))),
            { Date: { } date } => now.Map(at => Instant.FromDateTimeOffset(date) - at is var span && span > NodaTime.Duration.Zero
                ? Some(span)
                : Option<NodaTime.Duration>.None),
            _ => IO.pure(Option<NodaTime.Duration>.None),
        };

    internal IO<HttpResponseMessage> Sent(Frame frame, RemoteLimits? sending = null)
        => use(() => new FramesContent(writer => frame.Written(writer, sending ?? Receiving))).Bind(Sent).Bracket();

    internal IO<(HttpResponseMessage Response, T Reply, PipeReader Body)> Opened<T>(IO<HttpResponseMessage> sent, Func<Frame, Fin<T>> decode)
        => Timed(Exchange(sent, decode));

    internal IO<T> Posted<T>(IO<HttpResponseMessage> sent, Func<Frame, Fin<T>> decode)
        => Timed(Exchange(sent, decode).Using(opened => Frame.Ended(opened.Body).Map(_ => opened.Reply),
            static held => IO.liftVAsync(() => held.Body.CompleteAsync().ToUnit()).Ensuring(IO.lift(held.Response.Dispose))));

    private IO<(HttpResponseMessage Response, T Reply, PipeReader Body)> Exchange<T>(IO<HttpResponseMessage> sent, Func<Frame, Fin<T>> decode)
        => (from response in use(sent)
            from body in use(
                IO.liftAsync(env => response.Content.ReadAsStreamAsync(env.Token)).Map(static stream => PipeReader.Create(stream, s_reader)),
                static reader => IO.lift(() => reader.Complete()))
            from first in Frame.Read(body, Receiving)
            from reply in IO.lift(decode(first))
            select (Response: response, Reply: reply, Body: body))
            .BracketFail();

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
        => Error.Many(error.FoldM(leaf => {
            Error unwrapped = Frame.Unwrap(leaf);
            return Seq(unwrapped.IsType<Fault<StorageReason>>()
                ? unwrapped
                : ((unwrapped.Is(Errors.TimedOut) ? Some(StorageReason.TimedOut) : None) || unwrapped.Exception.Bind(Refusal.Transport))
                    .Map<Error>(reason => Fault.Of(reason, Endpoint, inner: unwrapped))
                    .IfNone(unwrapped));
        }).As());
}

internal sealed class FramesContent : HttpContent {
    private static readonly StreamPipeWriterOptions s_writer = new(leaveOpen: true);

    private readonly Func<PipeWriter, IO<bool>> _send;
    private readonly ChannelWriter<Unit>? _completed;
    private int _state;

    internal FramesContent(Func<PipeWriter, IO<bool>> send, ChannelWriter<Unit>? completed = null) {
        (_send, _completed) = (send, completed);
        Headers.ContentType = Frame.Media;
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken) {
        if (Interlocked.CompareExchange(ref _state, 1, 0) is not 0)
            return;

        try {
            _ = await IO.lift(() => PipeWriter.Create(stream, s_writer))
                .Bind(writer => Frame.Completed(writer, IO.lift(() => _send(writer)).Flatten()))
                .RunAsync(cancellationToken)
                .ConfigureAwait(false);
        } finally {
            _ = _completed?.TryComplete();
        }
    }

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }

    protected override void Dispose(bool disposing) {
        if (disposing && Interlocked.CompareExchange(ref _state, 2, 0) is 0)
            _ = _completed?.TryComplete();

        base.Dispose(disposing);
    }
}

internal sealed class UploadStream(PipeWriter writer, RemoteLimits limits) : Stream {
    private long _position;
    private bool _disposed;
    private bool _sinkClosed;

    internal bool SinkClosed => Volatile.Read(ref _sinkClosed);

    public override bool CanRead => false;

    public override bool CanSeek => false;

    public override bool CanWrite => !_disposed;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _position; set => throw new NotSupportedException(); }

    public override void Flush() => ObjectDisposedException.ThrowIf(_disposed, this);

    public override Task FlushAsync(CancellationToken cancellationToken)
        => cancellationToken.IsCancellationRequested ? Task.FromCanceled(cancellationToken) : Task.CompletedTask;

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => Written(buffer.AsMemory(offset, count)).Run();

    public override void Write(ReadOnlySpan<byte> buffer) {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (buffer.IsEmpty)
            return;

        byte[] rented = ArrayPool<byte>.Shared.Rent(buffer.Length);
        try {
            buffer.CopyTo(rented);
            Written(rented.AsMemory(0, buffer.Length)).Run();
        } finally {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default)
        => _ = await Written(buffer).RunAsync(cancellationToken).ConfigureAwait(false);

    protected override void Dispose(bool disposing) {
        _disposed |= disposing;
        base.Dispose(disposing);
    }

    private IO<Unit> Written(ReadOnlyMemory<byte> buffer)
        => IO.lift(() => ObjectDisposedException.ThrowIf(_disposed, this))
            .Bind(_ => Frame.WriteChunks(buffer, writer, limits)
                .IfFail(error => {
                    if (!StorageReason.IsCancelled(error) && (error.HasException<IOException>() || error.HasException<HttpRequestException>()))
                        Volatile.Write(ref _sinkClosed, true);
                    return IO.fail<bool>(error);
                }))
            .Bind(open => IO.lift(() => {
                if (!open)
                    Volatile.Write(ref _sinkClosed, true);

                _position = open ? checked(_position + buffer.Length) : Fault.Of(StorageReason.Unavailable, typeof(UploadStream)).Throw<long>();
            }));
}

internal sealed class DownloadStream(Connection connection, HttpResponseMessage response, PipeReader reader, string key, long length) : Stream {
    private long _remaining = length;
    private ReadOnlyMemory<byte> _pending;
    private bool _closed;
    private int _disposed;

    public override bool CanRead => Volatile.Read(ref _disposed) is 0;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining - _pending.Length; set => throw new NotSupportedException(); }

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => ReadInto(buffer.AsMemory(offset, count)).Run();

    public override int Read(Span<byte> buffer) {
        if (buffer.IsEmpty) {
            ObjectDisposedException.ThrowIf(!CanRead, this);
            return 0;
        }

        byte[] rented = ArrayPool<byte>.Shared.Rent(buffer.Length);
        try {
            int read = ReadInto(rented.AsMemory(0, buffer.Length)).Run();
            rented.AsSpan(0, read).CopyTo(buffer);
            return read;
        } finally {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => ReadInto(buffer).RunAsync(cancellationToken);

    private IO<int> ReadInto(Memory<byte> destination)
        => IO.lift(() => ObjectDisposedException.ThrowIf(!CanRead, this)).Bind(_ => (destination.IsEmpty, _closed, _pending.IsEmpty) switch {
            (true, _, _) or (_, true, _) => IO.pure(0),
            (_, _, false) => IO.lift(() => Copy(destination)),
            _ => Frame.Read(reader, connection.Receiving).Bind(frame => frame switch {
                Frame.Chunk { Bytes: var bytes } when bytes.Length <= _remaining => IO.lift(() => {
                    _remaining -= bytes.Length;
                    _pending = bytes;
                    return Copy(destination);
                }),
                Frame.Closed { Refusals.IsEmpty: true } when _remaining is 0 => Frame.Ended(reader).Bind(_ => IO.lift(() => {
                    _closed = true;
                    return 0;
                })),
                Frame.Closed { Refusals.IsEmpty: true } or Frame.Chunk
                    => IO.fail<int>(Fault.Of(StorageReason.Corrupt, (Key: key, Remaining: _remaining))),
                _ => IO.lift(frame.Expect<Frame.Chunk>()).Map(static _ => 0),
            }).MapFail(connection.Refused),
        });

    public override async ValueTask DisposeAsync() {
        try {
            _ = await when(Interlocked.Exchange(ref _disposed, 1) is 0,
                IO.liftVAsync(() => reader.CompleteAsync().ToUnit()).Ensuring(IO.lift(response.Dispose))).As().RunAsync().ConfigureAwait(false);
        } finally {
            await base.DisposeAsync().ConfigureAwait(false);
        }
    }

    protected override void Dispose(bool disposing) {
        try {
            _ = disposing && Interlocked.Exchange(ref _disposed, 1) is 0
                ? IO.lift(() => reader.Complete()).Ensuring(IO.lift(response.Dispose)).Run()
                : unit;
        } finally {
            base.Dispose(disposing);
        }
    }

    private int Copy(Memory<byte> destination) {
        int count = int.Min(_pending.Length, destination.Length);
        _pending[..count].CopyTo(destination);
        _pending = _pending[count..];
        return count;
    }
}
