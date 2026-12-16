using System.Collections.Generic;
using System.Globalization;
using System.IO.Pipelines;
using System.Net;
using System.Net.Http.Headers;
using CommunityToolkit.HighPerformance.Buffers;
using Nerdbank.MessagePack;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RemoteAddress(Uri Endpoint, RemoteCatalog Catalog, Option<HttpClient> Client = default, Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default)
    : StoreAddress {
    private static readonly StreamPipeReaderOptions s_reader = new(leaveOpen: true);

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Client.Match(
            Some: client => Welcomed(now, client),
            None: () => use(static () => new HttpClient(new SocketsHttpHandler { EnableMultipleHttp2Connections = true, KeepAlivePingDelay = TimeSpan.FromMinutes(1) }) {
                Timeout = Timeout.InfiniteTimeSpan,
            })
                .Bind(client => Welcomed(now, client))
                .BracketFail());

    internal IO<HttpResponseMessage> Sent(HttpClient client, HttpContent content)
        => (from request in use(() => new HttpRequestMessage(HttpMethod.Post, Endpoint) {
            Content = content,
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
        })
            from authenticated in Authenticate.Traverse(authenticate => authenticate(request)).As()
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

    internal IO<HttpResponseMessage> Sent(HttpClient client, Frame frame)
        => IO.lift(env => Frame.Serializer.Serialize(in frame, env.Token))
            .MapFail(Refused)
            .Bind(bytes => Sent(client, new ReadOnlyMemoryContent(bytes) { Headers = { ContentType = Frame.Media } }));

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

    private IO<StoreInterpreter> Welcomed(IO<Instant> now, HttpClient client)
        => Posted(Sent(client, new Frame.Hello(Frame.Protocol)), static answer => answer.Expect<Frame.Welcome>())
            .Map(StoreInterpreter (welcome) => new RemoteInterpreter(
                now, this, client, welcome.Capabilities & RemoteCatalog.Forwarded, welcome.Types.ToFrozenSet(StringComparer.Ordinal)));
}

[GenerateShape(InferClosedTypePolymorphism = true)]
internal closed partial record Frame {
    internal const int Protocol = 5;

    internal static MessagePackSerializer Serializer { get; } = StoreCodec.MessagePack(PolyType.Abstractions.TypeShapeResolver.Resolve<Frame>()) with { MaxAsyncBuffer = 0 };

    internal static int ChunkBytes { get; } = (int)PipeOptions.Default.PauseWriterThreshold;

    internal static MediaTypeHeaderValue Media => new("application/x-msgpack");

    internal Fin<TFrame> Expect<TFrame>() where TFrame : Frame
        => this switch {
            TFrame expected => expected,
            Closed { Refusals: var refusals } => Refusal.Raised(refusals),
            Hello or Welcome or Run or Ran or Open or Chunk or Noticed => Fault.Of(DataReason.Unreadable, (Expected: typeof(TFrame), Frame: GetType())),
        };

    internal IO<bool> Written(PipeWriter output)
        => from sent in IO.liftVAsync(env => Serializer.SerializeAsync(output, this, env.Token).ToUnit())
           from flushed in IO.liftVAsync(env => output.FlushAsync(env.Token))
           select !flushed.IsCompleted;

    internal IO<bool> Streamed(PipeWriter output, Func<PipeWriter, IO<bool>> send)
        => from opened in Written(output)
           from sent in iff(opened, send(output), IO.pure(value: false)).As()
           from closed in iff(sent, new Closed([]).Written(output), IO.pure(value: false)).As()
           select closed;

    internal Fin<Seq<Reply>> Replies(int count)
        => Expect<Ran>().Bind(Fin<Seq<Reply>> (ran) => ran.Values.Count == count
            ? ran.Values
            : Fault.Of(DataReason.Unreadable, (Expected: count, Received: ran.Values.Count)));

    internal Fin<T> Acknowledged<T>() where T : Reply => Replies(1).Bind(static values => Reply.At<T>(values, 0));

    internal static IO<bool> Pump(Stream content, PipeWriter output) {
        return use(static () => MemoryOwner<byte>.Allocate(ChunkBytes)).Bind(Run).Bracket();

        IO<bool> Run(MemoryOwner<byte> buffer)
            => Monad.recur(unit, _ => IO.liftVAsync(env => content.ReadAtLeastAsync(buffer.Memory, buffer.Length, throwOnEndOfStream: false, env.Token))
                .Bind(count => count > 0
                    ? new Chunk(buffer.Memory[..count]).Written(output).Map(static open => Continue(unit, open))
                    : IO.pure(Next.Done<Unit, bool>(value: true)))).As();
    }

    internal static IO<bool> WriteChunks(ReadOnlyMemory<byte> data, PipeWriter output)
        => Monad.recur(data, remaining => {
            int size = int.Min(ChunkBytes, remaining.Length);
            return size > 0
                ? new Chunk(remaining[..size]).Written(output).Map(open => Continue(remaining[size..], open))
                : IO.pure(Next.Done<ReadOnlyMemory<byte>, bool>(value: true));
        }).As();

    internal static IO<Frame> Read(PipeReader input)
        => IO.liftVAsync(env => Serializer.DeserializeAsync<Frame>(input, env.Token))
            .Bind(static frame => IO.lift(Optional(frame).ToFin(Fault.Of(DataReason.Unreadable, typeof(Frame)))));

    internal static Source<T> Received<T>(PipeReader input, Func<Error, Error> refused) where T : Frame {
        return new(SourceT.liftIO<IO, IAsyncEnumerator<Frame?>>(useAsync(IO.token
                .Map(token => Serializer.DeserializeEnumerableAsync<Frame>(input, token).GetAsyncEnumerator(token))))
            .Bind(Receive));

        SourceT<IO, T> Receive(IAsyncEnumerator<Frame?> frames)
            => SourceT.foreverM(IO.liftVAsync(frames.MoveNextAsync)
                    .MapFail(refused)
                    .Bind(has => has
                        ? IO.lift(Optional(frames.Current).ToFin(Fault.Of(DataReason.Unreadable, typeof(Frame))))
                        : IO.fail<Frame>(Fault.Of(DataReason.Unavailable, typeof(Closed)))))
                .Bind(static frame => frame is Closed { Refusals.IsEmpty: true }
                    ? SourceT.empty<IO, T>()
                    : SourceT.liftIO<IO, T>(IO.lift(frame.Expect<T>())));
    }

    internal static IO<T> Completed<T>(PipeWriter writer, IO<T> send)
        => use(IO.pure(writer), static pipe => IO.liftVAsync(() => pipe.CompleteAsync().ToUnit()))
            .Bind(held => send.IfFail(error => IO.liftVAsync(() => held.CompleteAsync(error.ToException()).ToUnit())
                .Uninterrupted.Bind(_ => IO.fail<T>(error))))
            .Bracket();

    private static Next<TState, bool> Continue<TState>(TState state, bool open) => open ? Next.Loop<TState, bool>(state) : Next.Done<TState, bool>(value: false);

    internal sealed record Hello(int Version) : Frame;

    internal sealed record Welcome(StoreCapabilities Capabilities, Seq<string> Types) : Frame;

    internal sealed record Run(Option<Scope> Scope, Seq<Command> Commands) : Frame;

    internal sealed record Ran(Seq<Reply> Values) : Frame;

    internal sealed record Open(StreamRequest Stream) : Frame;

    internal sealed record Chunk(ReadOnlyMemory<byte> Bytes) : Frame;

    internal sealed record Noticed(ChangeNotice Notice) : Frame;

    internal sealed record Closed(Seq<Refusal> Refusals) : Frame;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StreamRequest {
    internal sealed record ReadBlob(string Key, BlobRead Read) : StreamRequest;

    internal sealed record WriteBlob(BlobTarget Target, BlobHeaders Headers, Option<Precondition> When) : StreamRequest;

    internal sealed record Watch(string Channel, Option<string> Prefix) : StreamRequest;

    internal sealed record Follow(string Subscriber, Seq<string> Channels) : StreamRequest;
}

internal sealed record Refusal(DataReason Reason, string Subject, Option<int> Index) {
    internal static Seq<Refusal> Of(Error error)
        => toSeq(error.AsIterable()).Map(static leaf => leaf.Filter<Fault<DataReason>>().Head switch {
            Fault<DataReason> fault => new Refusal(fault.Reason.IfNone(DataReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{fault.Subject}"), fault.Index),
            _ => new Refusal(leaf.Exception.Bind(Transport).IfNone(DataReason.Unavailable), leaf.Message, None),
        }) switch {
            { IsEmpty: true } => [new Refusal(DataReason.Unavailable, error.Message, None)],
            var refusals => refusals,
        };

    internal static Error Raised(Seq<Refusal> refusals)
        => refusals switch {
            { IsEmpty: true } => Fault.Of(DataReason.Unavailable, typeof(Frame.Closed)),
            _ => Error.Many(refusals.Map<Error>(static refusal => Fault.Of(refusal.Reason, refusal.Subject, refusal.Index))),
        };

    internal static Option<DataReason> Transport(Exception thrown)
        => thrown switch {
            OperationCanceledException => None,
            MessagePackSerializationException { InnerException: { } inner } => Transport(inner) || Some(DataReason.Unreadable),
            HttpRequestException { HttpRequestError: HttpRequestError.UserAuthenticationError } => Some(DataReason.AccessDenied),
            HttpRequestException { HttpRequestError: HttpRequestError.VersionNegotiationError or HttpRequestError.ExtendedConnectNotSupported }
                => Some(DataReason.Unsupported),
            HttpRequestException { HttpRequestError: HttpRequestError.InvalidResponse } or MessagePackSerializationException or EndOfStreamException
                => Some(DataReason.Unreadable),
            HttpRequestException or IOException or TimeoutException => Some(DataReason.Unavailable),
            _ => None,
        };
}
