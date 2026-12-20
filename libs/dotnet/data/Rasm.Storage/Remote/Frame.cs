using System.Buffers;
using System.Globalization;
using System.IO.Pipelines;
using System.Net.Http.Headers;
using System.Text;
using CommunityToolkit.HighPerformance.Buffers;
using Nerdbank.MessagePack;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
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
        => use(() => new FrameBuffer((limits ?? RemoteLimits.Default).MaxFrameBytes))
            .Bind(buffer =>
                from encoded in IO.env.Bind(env => IO.lift(() => Serializer.Serialize(buffer, this, env.Token)))
                from flushed in IO.liftVAsync(env => output.WriteAsync(buffer.WrittenMemory, env.Token))
                select flushed.IsCanceled ? Errors.Cancelled.Throw<bool>() : !flushed.IsCompleted)
            .Bracket()
            .MapFail(Unwrap);

    internal IO<bool> Streamed(PipeWriter output, RemoteLimits limits, Func<IO<bool>> send)
        => Written(output, limits).Bind(open => iff(open, send(), IO.pure(value: false)).As())
            .Bind(open => iff(open, new Closed([]).Written(output, limits), IO.pure(value: false)).As());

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
        => IO.lift(() => new BoundedPipeReader(input, limits.MaxFrameBytes)).Bind(ReadOrEnd).Bind(static found => found.Match(
                Some: IO.pure,
                None: static () => IO.fail<Frame>(Fault.Of(StorageReason.Unavailable, typeof(Closed)))))
            .Bind(frame => IO.lift(Fault.Unless(
                frame is not Chunk chunk || (chunk.Bytes.Length is > 0 && chunk.Bytes.Length <= limits.MaxChunkBytes),
                StorageReason.Invalid,
                (Limit: nameof(RemoteLimits.MaxChunkBytes), limits.MaxChunkBytes))).Map(_ => frame));

    internal static IO<Unit> Ended(PipeReader input)
        => IO.liftVAsync(async env => {
            ReadResult read = await input.ReadAsync(env.Token).ConfigureAwait(false);
            input.AdvanceTo(read.Buffer.Start, read.Buffer.Start);
            return (read.IsCanceled, read.IsCompleted, read.Buffer.IsEmpty) switch {
                (true, _, _) => Errors.Cancelled.Throw<Unit>(),
                (_, true, true) => unit,
                _ => Fault.Of(StorageReason.Unreadable, "Unexpected data after the final frame").Throw<Unit>(),
            };
        });

    private static IO<Option<Frame>> ReadOrEnd(BoundedPipeReader bounded)
        => IO.liftVAsync(async env => {
            ReadResult peek = await bounded.ReadAsync(env.Token).ConfigureAwait(false);
            bool emptyEof = peek.Buffer.IsEmpty && peek.IsCompleted;
            bounded.AdvanceTo(peek.Buffer.Start, peek.Buffer.Start);
            return (peek.IsCanceled, emptyEof) switch {
                (true, _) => Errors.Cancelled.Throw<Option<Frame>>(),
                (_, true) => None,
                _ => await Serializer.DeserializeAsync<Frame>(bounded, env.Token).ConfigureAwait(false) is Frame frame
                    ? Some(frame)
                    : Fault.Of(StorageReason.Unreadable, typeof(Frame)).Throw<Option<Frame>>(),
            };
        }).MapFail(Unwrap);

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

    internal static Error Unwrap(Error error) => error.Exception.Bind(Unwrapped).IfNone(error);

    private static Option<Error> Unwrapped(Exception thrown)
        => thrown switch {
            ErrorException raised => Some(raised.ToError()),
            { InnerException: { } inner } => Unwrapped(inner),
            _ => None,
        };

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

file sealed class FrameBuffer(int byteLimit) : IBufferWriter<byte>, IDisposable {
    private readonly ArrayPoolBufferWriter<byte> _bytes = new();

    private int Remaining => byteLimit - _bytes.WrittenCount;

    internal ReadOnlyMemory<byte> WrittenMemory => _bytes.WrittenMemory;

    public void Advance(int count) => _bytes.Advance(count <= Remaining ? count : LimitExceeded());

    public Memory<byte> GetMemory(int sizeHint = 0) => _bytes.GetMemory(Reserve(sizeHint));

    public Span<byte> GetSpan(int sizeHint = 0) => _bytes.GetSpan(Reserve(sizeHint));

    public void Dispose() => _bytes.Dispose();

    private int Reserve(int requested)
        => requested <= Encoding.UTF8.GetMaxByteCount(int.Min(Remaining, int.MaxValue / 4)) + sizeof(uint) + sizeof(byte) ? requested : LimitExceeded();

    private int LimitExceeded() => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFrameBytes), MaxFrameBytes: byteLimit)).Throw<int>();
}

internal sealed class BoundedPipeReader(PipeReader inner, int maxFrameBytes) : PipeReader {
    private ReadOnlySequence<byte> _current;
    private long _frameBytes;
    private bool _limitReached;

    public override void AdvanceTo(SequencePosition consumed) => AdvanceTo(consumed, consumed);

    public override void AdvanceTo(SequencePosition consumed, SequencePosition examined) {
        _limitReached = _frameBytes + _current.Slice(0, examined).Length >= maxFrameBytes;
        _frameBytes += _current.Slice(0, consumed).Length;
        _current = default;
        inner.AdvanceTo(consumed, examined);
    }

    public override void CancelPendingRead() => inner.CancelPendingRead();

    public override void Complete(Exception? exception = null) => inner.Complete(exception);

    public override ValueTask CompleteAsync(Exception? exception = null) => inner.CompleteAsync(exception);

    public override async ValueTask<ReadResult> ReadAsync(CancellationToken cancellationToken = default) {
        ThrowIfAtLimit();
        ReadResult raw = await inner.ReadAsync(cancellationToken).ConfigureAwait(false);
        return Slice(raw);
    }

    public override bool TryRead(out ReadResult result) {
        ThrowIfAtLimit();
        bool available = inner.TryRead(out ReadResult raw);
        result = available ? Slice(raw) : default;
        return available;
    }

    private ReadResult Slice(ReadResult raw) {
        long remaining = maxFrameBytes - _frameBytes;
        _current = raw.Buffer.Slice(0, long.Min(raw.Buffer.Length, remaining));
        return new ReadResult(_current, raw.IsCanceled, raw.IsCompleted && raw.Buffer.Length <= remaining);
    }

    private void ThrowIfAtLimit() => _ = _limitReached
        ? Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFrameBytes), MaxFrameBytes: maxFrameBytes)).Throw<Unit>()
        : unit;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StreamRequest {
    internal sealed record ReadBlob(string Key, BlobRead Read) : StreamRequest;

    internal sealed record WriteBlob(BlobTarget Target, BlobHeaders Headers, Option<Precondition> When, bool RequireTerminator = false) : StreamRequest;

    internal sealed record Watch(string Channel, Option<string> Prefix) : StreamRequest;

    internal sealed record Follow(string Subscriber, Seq<string> Channels) : StreamRequest;

    internal sealed record Subscribe(string Channel, Option<string> Prefix) : StreamRequest;
}

internal sealed record Refusal(StorageReason Reason, string Subject, Option<int> Index, Option<NodaTime.Duration> RetryAfter = default) {
    internal static Seq<Refusal> Of(Error error)
        => error.FoldM(static leaf => Seq(leaf switch {
            Fault<StorageReason> { Subject: RetryAfter { Subject: var subject, Delay: var delay } } fault
                => new Refusal(fault.Reason.IfNone(StorageReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{subject}"), fault.Index, Some(delay)),
            Fault<StorageReason> fault
                => new Refusal(fault.Reason.IfNone(StorageReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{fault.Subject}"), fault.Index),
            _ => new Refusal(leaf.Is(Errors.TimedOut) ? StorageReason.TimedOut : leaf.Exception.Bind(Transport).IfNone(StorageReason.Unavailable), leaf.Message, None),
        })).As() switch {
            { IsEmpty: true } => [new Refusal(StorageReason.Unavailable, error.Message, None)],
            var refusals => refusals,
        };

    internal static Error Raised(Seq<Refusal> refusals)
        => refusals switch {
            { IsEmpty: true } => Fault.Of(StorageReason.Unavailable, typeof(Frame.Closed)),
            _ => Error.Many(refusals.Map<Error>(static refusal => refusal.RetryAfter.Match(
                Some: delay => new Fault<StorageReason>(new RetryAfter(refusal.Subject, delay), refusal.Reason, refusal.Index),
                None: () => Fault.Of(refusal.Reason, refusal.Subject, refusal.Index)))),
        };

    internal static Option<StorageReason> Transport(Exception thrown)
        => thrown switch {
            OperationCanceledException { InnerException: TimeoutException } or TimeoutException => Some(StorageReason.TimedOut),
            OperationCanceledException => None,
            MessagePackSerializationException { InnerException: { } inner } => Transport(inner) || Some(StorageReason.Unreadable),
            HttpRequestException { HttpRequestError: HttpRequestError.UserAuthenticationError } => Some(StorageReason.AccessDenied),
            HttpRequestException { HttpRequestError: HttpRequestError.VersionNegotiationError or HttpRequestError.ExtendedConnectNotSupported }
                => Some(StorageReason.Unsupported),
            HttpRequestException { HttpRequestError: HttpRequestError.InvalidResponse } or MessagePackSerializationException or EndOfStreamException
                => Some(StorageReason.Unreadable),
            HttpRequestException or IOException => Some(StorageReason.Unavailable),
            _ => None,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record FilterExpression {
    internal sealed record All(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Any(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Not(FilterExpression Term) : FilterExpression;

    internal sealed record Compare(string Column, CompareOp Op, FilterValue Value) : FilterExpression;

    internal sealed record In(string Column, Seq<FilterValue> Values) : FilterExpression;

    internal sealed record IsNull(string Column) : FilterExpression;

    internal static FilterExpression From<T>(Filter<T> filter) where T : class
        => filter.Fold<FilterExpression>(
            static terms => new All(terms),
            static terms => new Any(terms),
            static term => new Not(term),
            static comparison => new Compare(comparison.Column.MemberName, comparison.Op, comparison.Value),
            static members => new In(members.Column.MemberName, members.Values),
            static absent => new IsNull(absent.Column.MemberName));

    internal Fin<Unit> Validate(RemoteLimits limits) => Visit(limits, limits.MaxFilterNodes, 1, this).Map(static _ => unit);

    private static Fin<int> Visit(RemoteLimits limits, int remaining, int depth, FilterExpression expression) {
        return (remaining, depth, expression) switch {
            ( <= 0, _, _) => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFilterNodes), limits.MaxFilterNodes)),
            (_, var level, _) when level > limits.MaxFilterDepth
                => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFilterDepth), Depth: level, limits.MaxFilterDepth)),
            (_, _, All all) => VisitTerms(all.Terms),
            (_, _, Any any) => VisitTerms(any.Terms),
            (_, _, Not { Term: var term }) => Visit(limits, remaining - 1, depth + 1, term),
            (_, _, In { Values: var values }) when values.Count > limits.MaxInValues
                => Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxInValues), values.Count, limits.MaxInValues)),
            (_, _, Compare or In or IsNull) => remaining - 1,
        };

        Fin<int> VisitTerms(Seq<FilterExpression> terms)
            => Foldable.foldM((left, term) => Visit(limits, left, depth + 1, term), remaining - 1, terms).As();
    }

    internal Fin<Filter<T>> Bind<T>() where T : class
        => this switch {
            All { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.All(bound)),
            Any { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.Any(bound)),
            Not { Term: var term } => term.Bind<T>().Map<Filter<T>>(static bound => new Filter<T>.Not(bound)),
            Compare { Column: var column, Op: var op, Value: var value } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.Compare(bound, op, value)),
            In { Column: var column, Values: var values } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.In(bound, values)),
            IsNull { Column: var column } => ColumnRef<T>.Named(column).Map<Filter<T>>(static bound => new Filter<T>.IsNull(bound)),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Command {
    internal Fin<Command> Validate(RemoteLimits limits) => Predicate().Traverse(filter => filter.Validate(limits)).As().Map(_ => this);

    protected virtual Option<FilterExpression> Predicate() => None;

    internal sealed record GetDocument(string Collection, string Key) : Command;

    internal sealed record PutDocument(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When) : Command;

    internal sealed record DeleteDocument(string Collection, string Key, Option<Precondition> When) : Command;

    internal sealed record ListDocuments(string Collection, Page Page) : Command;

    internal sealed record GetValue(string Keyspace, string Key) : Command;

    internal sealed record SetValue(string Keyspace, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry) : Command;

    internal sealed record RemoveValue(string Keyspace, string Key, Option<Precondition> When) : Command;

    internal sealed record ScanValues(string Keyspace, Page Page) : Command;

    internal sealed record SelectRows(string Type, Option<FilterExpression> Where, Seq<(string Column, SortOrder Order)> Order, Option<int> Limit) : Command {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command;

    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command {
        protected override Option<FilterExpression> Predicate() => Some(Where);
    }

    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command {
        protected override Option<FilterExpression> Predicate() => Some(Where);
    }

    internal sealed record Reconcile(SchemaMode Mode) : Command;

    internal sealed record Maintain(MaintenanceMode Mode, Retention Retention) : Command;

    internal sealed record AppendEvents(string Type, StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags) : Command;

    internal sealed record ReadEvents(string Type, Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit) : Command;

    internal sealed record Enqueue(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<Dedupe> Dedupe)
        : Command;

    internal sealed record Lease(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition) : Command;

    internal sealed record UpdateLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command;

    internal sealed record Release(string Queue, WorkId Id, ReleaseAction Action) : Command;

    internal sealed record Inspect(string Queue, WorkFilter Where) : Command;

    internal sealed record HeadBlob(string Key) : Command;

    internal sealed record WriteBlob(BlobTarget Target, ReadOnlyMemory<byte> Data, BlobHeaders Headers, Option<Precondition> When) : Command;

    internal sealed record CopyBlob(BlobTarget Target, string SourceKey, BlobHeaders Headers, Option<Precondition> When) : Command;

    internal sealed record DeleteBlob(string Key, Option<Precondition> When) : Command;

    internal sealed record ListBlobs(Page Page) : Command;

    internal sealed record PresignBlob(string Key, PresignMethod Method, NodaTime.Duration Expiry) : Command;

    internal sealed record PrepareStage(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries) : Command;

    internal sealed record SealStage(Guid StageId, string Prefix, DigestKind Digest) : Command;

    internal sealed record CommitStage(Guid StageId, string Prefix, Option<Precondition> When) : Command;

    internal sealed record DiscardStage(Guid StageId, string Prefix) : Command;

    internal sealed record RecoverStages(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When, Option<Guid> Stage) : Command;

    internal sealed record QueryIndex(string Type, SearchMode Mode, Option<FilterExpression> Filter, int Limit) : Command {
        protected override Option<FilterExpression> Predicate() => Filter;
    }

    internal sealed record RebuildIndex(string Type) : Command;

    internal sealed record EvictKey(string Region, string Key) : Command;

    internal sealed record EvictTag(string Region, string Tag) : Command;

    internal sealed record Publish(string Channel, string Message) : Command;

    internal sealed record ListDocumentValues(string Collection, Page Page) : Command;

    internal sealed record SelectRowsSeek(
        string Type,
        Option<FilterExpression> Where,
        Seq<(string Column, SortOrder Order, NullOrder Nulls)> Order,
        Option<Seq<(string Column, Option<FilterValue> Value)>> After,
        Option<int> Limit) : Command {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record CountRows(string Type, Option<FilterExpression> Where) : Command {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record ExistsRows(string Type, Option<FilterExpression> Where) : Command {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record LeaseBounded(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition, Option<int> MaxActive) : Command;

    internal sealed record ApplyLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command;

    internal sealed record InspectSummary(string Queue, WorkFilter Where) : Command;

    internal sealed record RemoveCacheKey(string Region, string Key, CacheRemoval Mode) : Command;

    internal sealed record EvictTags(string Region, Seq<string> Tags) : Command;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Reply {
    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : Reply
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(StorageReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

    internal static Fin<Hit<TResult>> Convert<T, TResult>(Hit<T> hit, Func<T, Fin<TResult>> convert) where T : class where TResult : class
        => convert(hit.Value).Map(value => new Hit<TResult>(value, hit.Score, hit.Highlights));

    internal sealed record Void : Reply;

    internal sealed record Flag(bool Value) : Reply;

    internal sealed record Count(Option<long> Value) : Reply;

    internal sealed record Revised(Revision Value) : Reply;

    internal sealed record Document(Option<Stored<EncodedBytes>> Value) : Reply;

    internal sealed record Documents(Seq<Stored<Unit>> Value) : Reply;

    internal sealed record Entry(Option<(EncodedBytes Value, Revision Revision)> Value) : Reply;

    internal sealed record Strings(Seq<string> Value) : Reply;

    internal sealed record Encoded(Seq<EncodedBytes> Value) : Reply;

    internal sealed record SchemaSteps(Seq<SchemaStep> Value) : Reply;

    internal sealed record MaintenanceSteps(Seq<MaintenanceStep> Value) : Reply;

    internal sealed record Receipt(StreamReceipt Value) : Reply;

    internal sealed record Events(Seq<RecordedEvent<EncodedBytes>> Value) : Reply;

    internal sealed record Work(WriteOutcome<WorkId> Value) : Reply;

    internal sealed record Leases(Seq<Lease<EncodedBytes, EncodedBytes>> Value) : Reply;

    internal sealed record LeaseStatus(LeaseOutcome Value) : Reply;

    internal sealed record WorkItems(Seq<WorkItem<EncodedBytes, EncodedBytes>> Value) : Reply;

    internal sealed record Blobs(Seq<BlobMeta> Value) : Reply;

    internal sealed record File(WriteOutcome<FileReceipt> Value) : Reply;

    internal sealed record Link(Uri Value) : Reply;

    internal sealed record Manifests(Seq<StageManifest> Value) : Reply;

    internal sealed record Hits(Seq<Hit<EncodedBytes>> Value) : Reply;

    internal sealed record DocumentValues(Seq<Stored<EncodedBytes>> Value) : Reply;

    internal sealed record LeaseResult(LeaseTransition Value) : Reply;

    internal sealed record WorkSummaries(Seq<WorkSummary> Value) : Reply;
}
