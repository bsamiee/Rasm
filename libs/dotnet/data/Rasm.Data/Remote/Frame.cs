using System.Collections.Generic;
using System.Globalization;
using System.IO.Pipelines;
using System.Net.Http.Headers;
using CommunityToolkit.HighPerformance.Buffers;
using Nerdbank.MessagePack;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

[GenerateShape(InferClosedTypePolymorphism = true)]
internal closed partial record Frame {
    internal const int Protocol = 6;

    internal static MessagePackSerializer Serializer { get; } = new() { MaxAsyncBuffer = 0 };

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

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record FilterExpression {
    internal sealed record All(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Any(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Not(FilterExpression Term) : FilterExpression;

    internal sealed record Compare(string Column, CompareOp Op, FilterValue Value) : FilterExpression;

    internal sealed record In(string Column, Seq<FilterValue> Values) : FilterExpression;

    internal sealed record IsNull(string Column) : FilterExpression;

    internal static FilterExpression From<T>(Filter<T> filter) where T : class
        => filter switch {
            Filter<T>.All { Terms: var terms } => new All(terms.Map(static term => From(term))),
            Filter<T>.Any { Terms: var terms } => new Any(terms.Map(static term => From(term))),
            Filter<T>.Not { Term: var term } => new Not(From(term)),
            Filter<T>.Compare { Column: var column, Op: var op, Value: var value } => new Compare(column.MemberName, op, value),
            Filter<T>.In { Column: var column, Values: var values } => new In(column.MemberName, values),
            Filter<T>.IsNull { Column: var column } => new IsNull(column.MemberName),
        };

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
    internal sealed record GetDocument(string Collection, string Key) : Command;

    internal sealed record PutDocument(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When) : Command;

    internal sealed record DeleteDocument(string Collection, string Key, Option<Precondition> When) : Command;

    internal sealed record ListDocuments(string Collection, Page Page) : Command;

    internal sealed record GetValue(string Keyspace, string Key) : Command;

    internal sealed record SetValue(string Keyspace, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry) : Command;

    internal sealed record RemoveValue(string Keyspace, string Key, Option<Precondition> When) : Command;

    internal sealed record ScanValues(string Keyspace, Page Page) : Command;

    internal sealed record SelectRows(string Type, Option<FilterExpression> Where, Seq<(string Column, SortOrder Order)> Order, Option<int> Limit) : Command;

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command;

    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command;

    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command;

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

    internal sealed record RecoverStages(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When) : Command;

    internal sealed record QueryIndex(string Type, SearchMode Mode, Option<FilterExpression> Filter, int Limit) : Command;

    internal sealed record RebuildIndex(string Type) : Command;

    internal sealed record EvictKey(string Region, string Key) : Command;

    internal sealed record EvictTag(string Region, string Tag) : Command;

    internal sealed record Publish(string Channel, string Message) : Command;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Reply {
    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : Reply
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(DataReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class
        => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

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
}
