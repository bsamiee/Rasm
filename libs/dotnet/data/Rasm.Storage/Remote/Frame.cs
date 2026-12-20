using System.Buffers;
using System.IO.Pipelines;
using System.Net.Http.Headers;
using System.Text;
using CommunityToolkit.HighPerformance.Buffers;
using Nerdbank.MessagePack;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Storage.Remote;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
internal enum WireFeatures {
    None = 0,
    UploadTerminator = 1 << 0,
    ListDocumentValues = 1 << 1,
    RecordQueries = 1 << 2,
    WorkControls = 1 << 3,
    CacheControl = 1 << 4,
    DocumentBatchMatching = 1 << 5,
}

// --- [MODELS] --------------------------------------------------------------------------

[GenerateShape(InferClosedTypePolymorphism = true)]
internal closed partial record Frame {
    internal const int Protocol = 6;
    internal const WireFeatures SupportedFeatures = WireFeatures.UploadTerminator | WireFeatures.ListDocumentValues
        | WireFeatures.RecordQueries | WireFeatures.WorkControls | WireFeatures.CacheControl | WireFeatures.DocumentBatchMatching;

    internal static MessagePackSerializer Serializer { get; } = new() {
        MaxAsyncBuffer = 0,
        ConverterFactories = StoreCodec.BuiltInFactories,
    };

    internal static int ChunkEnvelopeBytes { get; } = Serializer.Serialize<Frame>(new Chunk(new byte[1]), CancellationToken.None).Length - 1 + sizeof(uint) - sizeof(byte);

    internal static MediaTypeHeaderValue Media => new("application/x-msgpack");

    internal Fin<TFrame> Expect<TFrame>() where TFrame : Frame
        => this switch {
            TFrame expected => expected,
            Closed { Refusals: var refusals } => Refusal.Raised(refusals),
            Hello or Welcome or Run or Ran or Open or Chunk or Noticed or UploadCommitted
                => Fault.Of(StorageReason.Unreadable, (Expected: typeof(TFrame), Frame: GetType())),
        };

    internal IO<bool> Written(PipeWriter output, RemoteLimits? limits = null)
        => IO.liftVAsync(async env => {
            using FrameBuffer buffer = new((limits ?? RemoteLimits.Default).MaxFrameBytes);
            FlushResult flushed = await output.WriteAsync(buffer.Encode(this, env.Token), env.Token).ConfigureAwait(false);
            return flushed.IsCanceled ? Errors.Cancelled.Throw<bool>() : !flushed.IsCompleted;
        }).MapFail(Refusal.Unwrap);

    internal IO<bool> Streamed(PipeWriter output, RemoteLimits limits, Func<IO<bool>> send)
        => Written(output, limits).Bind(open => open ? send() : IO.pure(value: false))
            .Bind(open => open ? new Closed([]).Written(output, limits) : IO.pure(value: false));

    internal Fin<Seq<Reply>> Replies(int count)
        => Expect<Ran>().Bind(Fin<Seq<Reply>> (ran) => ran.Values.Count == count
            ? ran.Values
            : Fault.Of(StorageReason.Unreadable, (Expected: count, Received: ran.Values.Count)));

    internal Fin<T> Acknowledged<T>() where T : Reply => Replies(1).Bind(static values => Reply.At<T>(values, 0));

    internal static IO<(bool Open, long ByteCount)> Pump(Stream content, PipeWriter output, RemoteLimits limits, Action<Error>? onSourceError = null)
        => use(() => MemoryOwner<byte>.Allocate(limits.ChunkBytes)).Bind(buffer => IO.lift(() =>
            Monad.recur(0L, total => IO.liftVAsync(env => content.ReadAsync(buffer.Memory, env.Token))
                .IfFail(error => {
                    onSourceError?.Invoke(error);
                    return IO.fail<int>(error);
                })
                .Bind(count => count is 0
                    ? IO.pure(Next.Done<long, (bool Open, long ByteCount)>((true, total)))
                    : new Chunk(buffer.Memory[..count]).Written(output, limits).Map(open => open
                        ? Next.Loop<long, (bool Open, long ByteCount)>(checked(total + count))
                        : Next.Done<long, (bool Open, long ByteCount)>((false, checked(total + count)))))).As()).Flatten()).Bracket();

    internal static IO<bool> WriteChunks(ReadOnlyMemory<byte> data, PipeWriter output, RemoteLimits? limits = null) {
        RemoteLimits bounded = limits ?? RemoteLimits.Default;
        return IO.lift(() => Monad.recur(data, remaining =>
            int.Min(bounded.ChunkBytes, remaining.Length) is > 0 and var count
                ? new Chunk(remaining[..count]).Written(output, bounded).Map(open => open
                    ? Next.Loop<ReadOnlyMemory<byte>, bool>(remaining[count..])
                    : Next.Done<ReadOnlyMemory<byte>, bool>(value: false))
                : IO.pure(Next.Done<ReadOnlyMemory<byte>, bool>(value: true))).As()).Flatten();
    }

    internal static IO<Frame> Read(PipeReader input, RemoteLimits limits)
        => IO.liftVAsync(async env => {
            using FrameReader bounded = new(input, limits.MaxFrameBytes);
            return await Serializer.DeserializeAsync<Frame>(bounded, env.Token).ConfigureAwait(false) switch {
                null => Fault.Of(StorageReason.Unreadable, typeof(Frame)).Throw<Frame>(),
                Chunk { Bytes.Length: var count } when count is 0 || count > limits.MaxChunkBytes
                    => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxChunkBytes), Count: count, limits.MaxChunkBytes)).Throw<Frame>(),
                var frame => frame,
            };
        }).MapFail(Refusal.Unwrap);

    internal static IO<Unit> Ended(PipeReader input)
        => IO.liftVAsync(async env => {
            ReadResult read = await input.ReadAtLeastAsync(1, env.Token).ConfigureAwait(false);
            (bool, bool, bool) result = (read.IsCanceled, read.IsCompleted, read.Buffer.IsEmpty);
            input.AdvanceTo(read.Buffer.End);
            return result switch {
                (true, _, _) => Errors.Cancelled.Throw<Unit>(),
                (_, true, true) => unit,
                _ => Fault.Of(StorageReason.Unreadable, "Unexpected data after the final frame").Throw<Unit>(),
            };
        });

    internal static Source<T> Received<T>(PipeReader input, Func<Error, Error> refused, RemoteLimits limits) where T : Frame
        => new(SourceT.foreverM(Read(input, limits).MapFail(refused))
            .Bind(frame => frame switch {
                Closed { Refusals.IsEmpty: true } => SourceT.liftIO<IO, Unit>(Ended(input).MapFail(refused)).Bind(static _ => SourceT.empty<IO, T>()),
                _ => SourceT.liftIO<IO, T>(IO.lift(frame.Expect<T>())),
            }));

    internal static IO<Unit> ReceiveUpload(PipeReader input, Stream destination, RemoteLimits limits)
        => IO.lift(() => Monad.recur(0L, count => Read(input, limits).Bind(frame => frame switch {
            Chunk { Bytes: var bytes } => IO.liftVAsync(env => destination.WriteAsync(bytes, env.Token).ToUnit())
                .Map(_ => Next.Loop<long, Unit>(checked(count + bytes.Length))),
            UploadCommitted { ByteCount: var sent } when sent == count
                => Ended(input).Map(static _ => Next.Done<long, Unit>(unit)),
            UploadCommitted or Closed { Refusals.IsEmpty: true }
                => IO.fail<Next<long, Unit>>(Fault.Of(StorageReason.Corrupt, (Expected: count, Terminator: frame))),
            Closed { Refusals: var refusals } => IO.fail<Next<long, Unit>>(Refusal.Raised(refusals)),
            Hello or Welcome or Run or Ran or Open or Noticed
                => IO.fail<Next<long, Unit>>(Fault.Of(StorageReason.Unreadable, (Expected: typeof(Chunk), Frame: frame.GetType()))),
        })).As()).Flatten();

    internal static IO<T> Completed<T>(PipeWriter writer, IO<T> send)
        => IO.pure(writer).Using(_ => send, (pipe, result) => IO.liftVAsync(() =>
            pipe.CompleteAsync(result.Match<Exception?>(Succ: static _ => null, Fail: static error => error.ToException())).ToUnit()));

    internal sealed record Hello(int Version, WireFeatures Features = WireFeatures.None, RemoteLimits? Receiving = null) : Frame;

    internal sealed record Welcome(StoreCapabilities Capabilities, Seq<string> Types, WireFeatures Features = WireFeatures.None, RemoteLimits? Receiving = null) : Frame;

    internal sealed record Run(Option<Scope> Scope, Seq<Command> Commands, RemoteLimits? Receiving = null) : Frame {
        internal Fin<Seq<Command>> Validated(RemoteLimits limits)
            => Fault.Unless(
                    Commands.Count is > 0 && Commands.Count <= limits.MaxBatchCommands && (Scope.IsSome || Commands.Count is 1),
                    StorageReason.Invalid,
                    (Limit: nameof(RemoteLimits.MaxBatchCommands), Commands.Count, limits.MaxBatchCommands, Scope))
                .Bind(_ => Commands.Traverse(command => command.Validate(limits)).As());
    }

    internal sealed record Ran(Seq<Reply> Values) : Frame;

    internal sealed record Open(StreamRequest Stream, RemoteLimits? Receiving = null) : Frame;

    internal sealed record Chunk(ReadOnlyMemory<byte> Bytes) : Frame;

    internal sealed record Noticed(ChangeNotice Notice) : Frame;

    internal sealed record Closed(Seq<Refusal> Refusals) : Frame;

    internal sealed record UploadCommitted(long ByteCount) : Frame;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FrameBuffer(int byteLimit) : IBufferWriter<byte>, IDisposable {
    private readonly ArrayPoolBufferWriter<byte> _bytes = new();

    private int Remaining => byteLimit - _bytes.WrittenCount;

    internal ReadOnlyMemory<byte> Encode(Frame frame, CancellationToken token) {
        Frame.Serializer.Serialize(this, in frame, token);
        return _bytes.WrittenMemory;
    }

    public void Advance(int count) => _bytes.Advance(count <= Remaining ? count : LimitExceeded());

    public Memory<byte> GetMemory(int sizeHint = 0) => _bytes.GetMemory(Reserve(sizeHint));

    public Span<byte> GetSpan(int sizeHint = 0) => _bytes.GetSpan(Reserve(sizeHint));

    public void Dispose() => _bytes.Dispose();

    private int Reserve(int requested)
        => requested <= Encoding.UTF8.GetMaxByteCount(int.Min(Remaining, int.MaxValue / 4)) + sizeof(uint) + sizeof(byte) ? requested : LimitExceeded();

    private int LimitExceeded() => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFrameBytes), MaxFrameBytes: byteLimit)).Throw<int>();
}

file sealed class FrameReader(PipeReader inner, int maxFrameBytes) : PipeReader, IDisposable {
    private ReadOnlySequence<byte>? _borrowed;
    private long _remaining = maxFrameBytes;
    private bool _exhausted;

    public override void AdvanceTo(SequencePosition consumed) => AdvanceTo(consumed, consumed);

    public override void AdvanceTo(SequencePosition consumed, SequencePosition examined) {
        ReadOnlySequence<byte> buffer = _borrowed.GetValueOrDefault();
        _exhausted = buffer.Slice(0, examined).Length >= _remaining;
        _remaining -= buffer.Slice(0, consumed).Length;
        inner.AdvanceTo(consumed, examined);
        _borrowed = null;
    }

    public override void CancelPendingRead() => inner.CancelPendingRead();

    public override void Complete(Exception? exception = null) => inner.Complete(exception);

    public override async ValueTask<ReadResult> ReadAsync(CancellationToken cancellationToken = default)
        => _exhausted ? LimitExceeded() : Borrow(await inner.ReadAsync(cancellationToken).ConfigureAwait(false));

    public override bool TryRead(out ReadResult result) {
        (bool available, ReadResult raw) = _exhausted ? (false, LimitExceeded()) : (inner.TryRead(out ReadResult read), read);
        result = available ? Borrow(raw) : default;
        return available;
    }

    public void Dispose() {
        if (_borrowed is { } buffer)
            AdvanceTo(buffer.End);
    }

    private ReadResult Borrow(ReadResult read) {
        _borrowed = read.Buffer;
        return (read.IsCanceled, read.IsCompleted, read.Buffer.IsEmpty) switch {
            (true, _, _) => Errors.Cancelled.Throw<ReadResult>(),
            (_, true, true) when _remaining == maxFrameBytes => Fault.Of(StorageReason.Unavailable, typeof(Frame.Closed)).Throw<ReadResult>(),
            _ => new ReadResult(read.Buffer.Slice(0, long.Min(read.Buffer.Length, _remaining)), isCanceled: false, isCompleted: read.IsCompleted && read.Buffer.Length <= _remaining),
        };
    }

    private ReadResult LimitExceeded()
        => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFrameBytes), MaxFrameBytes: maxFrameBytes)).Throw<ReadResult>();
}
