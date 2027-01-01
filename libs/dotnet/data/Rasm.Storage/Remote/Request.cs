using System.ComponentModel;
using System.Globalization;
using System.Net.Sockets;
using LinqToDB;
using Nerdbank.MessagePack;
using Rasm.Storage.Caching;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Remote;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IReplyContract {
    public bool Accepts(Reply reply);
}

internal interface ICommand<out TReply> : IReplyContract where TReply : class {
    public Command Payload => (Command)this;

    bool IReplyContract.Accepts(Reply reply) => reply is TReply;

    public TReply? Read(Reply reply) => reply as TReply;
}

internal interface IRegisteredCommand {
    public string Type { get; }
}

internal interface IValueReply<out TValue> {
    public TValue Value { get; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StreamRequest {
    internal sealed record ReadBlob(string Key, BlobRead Read, Option<Revision> Revision = default) : StreamRequest;
    internal sealed record WriteBlob(BlobTarget Target, BlobHeaders Headers, Option<Precondition> When) : StreamRequest;
    internal sealed record Watch(string Channel, Option<string> Prefix) : StreamRequest;
    internal sealed record Follow(string Subscriber, Seq<string> Channels) : StreamRequest;
    internal sealed record ScanBlobs(Page Page) : StreamRequest;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Command {
    internal sealed record GetDocument(string Collection, string Key) : Command, ICommand<Reply.Document>;
    internal sealed record PutDocument(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When) : Command, ICommand<Reply.Revised>;
    internal sealed record DeleteDocument(string Collection, string Key, Option<Precondition> When) : Command, ICommand<Reply.Flag>;
    internal sealed record ListDocuments(string Collection, Page Page) : Command, ICommand<Reply.Documents>;
    internal sealed record GetValue(string Keyspace, string Key) : Command, ICommand<Reply.Entry>;
    internal sealed record SetValue(string Keyspace, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry) : Command, ICommand<Reply.Revised>;
    internal sealed record RemoveValue(string Keyspace, string Key, Option<Precondition> When) : Command, ICommand<Reply.Flag>;
    internal sealed record ScanValues(string Keyspace, Page Page) : Command, ICommand<Reply.Strings>;

    internal sealed record SelectRows(
        string Type,
        Option<FilterExpression> Where,
        Seq<(string Column, ListSortDirection Order, Sql.NullsPosition Nulls)> Order,
        Option<Seq<(string Column, Option<FilterValue> Value)>> After,
        Option<int> Limit) : Command, ICommand<Reply.Encoded>, IRegisteredCommand;

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command, ICommand<Reply.Count>, IRegisteredCommand;
    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command, ICommand<Reply.Count>, IRegisteredCommand;
    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command, ICommand<Reply.Count>, IRegisteredCommand;
    internal sealed record Reconcile(SchemaMode Mode) : Command, ICommand<Reply.SchemaSteps>;
    internal sealed record Maintain(Maintenance Policy, bool InspectOnly) : Command, ICommand<Reply.MaintenanceSteps>;
    internal sealed record AppendEvents(string Type, StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags) : Command, ICommand<Reply.Receipt>, IRegisteredCommand;
    internal sealed record ReadEvents(string Type, Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit) : Command, ICommand<Reply.Events>, IRegisteredCommand;

    internal sealed record Enqueue(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<Dedupe> Dedupe)
        : Command, ICommand<Reply.Work>;

    internal sealed record Lease(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition, Option<int> MaxActive) : Command, ICommand<Reply.Leases>;
    internal sealed record ApplyLease(string Queue, Guid Id, DeliveryToken Token, LeaseUpdate Update) : Command, ICommand<Reply.LeaseResult>;
    internal sealed record Release(string Queue, Guid Id, ReleaseAction Action) : Command, ICommand<Reply.Flag>;
    internal sealed record Inspect(string Queue, WorkFilter Where) : Command, ICommand<Reply.WorkItems>;
    internal sealed record InspectSummary(string Queue, WorkFilter Where) : Command, ICommand<Reply.WorkSummaries>;
    internal sealed record HeadBlob(string Key) : Command, ICommand<Reply.Blobs>;
    internal sealed record WriteBlob(BlobTarget Target, ReadOnlyMemory<byte> Data, BlobHeaders Headers, Option<Precondition> When) : Command, ICommand<Reply.File>;
    internal sealed record CopyBlob(BlobTarget Target, string SourceKey, BlobHeaders Headers, Option<Precondition> When) : Command, ICommand<Reply.File>;
    internal sealed record DeleteBlob(string Key, Option<Precondition> When) : Command, ICommand<Reply.Flag>;
    internal sealed record ListBlobs(Page Page) : Command, ICommand<Reply.Blobs>;
    internal sealed record PresignBlob(string Key, PresignMethod Method, NodaTime.Duration Expiry) : Command, ICommand<Reply.Link>;
    internal sealed record Stage(StageRequest Request) : Command, ICommand<Reply.Stages>;
    internal sealed record QueryIndex(string Type, SearchRequest Request, Option<FilterExpression> Filter, int Limit) : Command, ICommand<Reply.Hits>, IRegisteredCommand;
    internal sealed record RebuildIndex(string Type) : Command, ICommand<Reply.Void>, IRegisteredCommand;
    internal sealed record Publish(string Channel, string Message) : Command, ICommand<Reply.Count>;
    internal sealed record ListDocumentValues(string Collection, Page Page) : Command, ICommand<Reply.DocumentValues>;
    internal sealed record CountRows(string Type, Option<FilterExpression> Where) : Command, ICommand<Reply.Count>, IRegisteredCommand;
    internal sealed record ExistsRows(string Type, Option<FilterExpression> Where) : Command, ICommand<Reply.Flag>, IRegisteredCommand;
    internal sealed record RemoveCache(string Region, string Key, CacheRemoval Mode) : Command, ICommand<Reply.Void>;
    internal sealed record EvictTags(string Region, Seq<string> Tags) : Command, ICommand<Reply.Void>;

    internal (StoreCapabilities Capability, Option<FilterExpression> Filter) Requirements => this switch {
        GetDocument or PutDocument or ListDocuments or ListDocumentValues => (StoreCapabilities.Documents, None),
        DeleteDocument => (StoreCapabilities.DeleteDocument, None),
        GetValue or SetValue or RemoveValue or ScanValues => (StoreCapabilities.Values, None),
        SelectRows { Where: var where } => (StoreCapabilities.Rows, where),
        CountRows { Where: var where } => (StoreCapabilities.Rows, where),
        ExistsRows { Where: var where } => (StoreCapabilities.Rows, where),
        WriteRows or Reconcile => (StoreCapabilities.Rows, None),
        UpdateRows { Where: var where } => (StoreCapabilities.MutateRows, Some(where)),
        DeleteRows { Where: var where } => (StoreCapabilities.MutateRows, Some(where)),
        Maintain => (StoreCapabilities.Maintain, None),
        AppendEvents or ReadEvents => (StoreCapabilities.Events, None),
        Enqueue or Lease or ApplyLease or Release or Inspect or InspectSummary => (StoreCapabilities.Queues, None),
        HeadBlob or WriteBlob or CopyBlob or DeleteBlob or ListBlobs => (StoreCapabilities.Blobs, None),
        PresignBlob => (StoreCapabilities.PresignBlob, None),
        Stage => (StoreCapabilities.Stages, None),
        QueryIndex { Filter: var where } => (StoreCapabilities.Search, where),
        RebuildIndex => (StoreCapabilities.Search, None),
        RemoveCache or EvictTags => (StoreCapabilities.Cache, None),
        Publish => (StoreCapabilities.Publish, None),
    };

    internal bool Writes => this is not (GetDocument or ListDocuments or ListDocumentValues or GetValue or ScanValues
        or SelectRows or CountRows or ExistsRows or ReadEvents or Inspect or InspectSummary or HeadBlob or ListBlobs
        or PresignBlob or Stage { Request: StageRequest.Lookup } or QueryIndex or Reconcile { Mode: SchemaMode.PlanOnly } or Maintain { InspectOnly: true });

    internal Fin<Command> Validate(RemoteLimits limits)
        => Requirements.Filter.Match(Some: filter => filter.Validate(limits).Map(_ => this), None: () => this);
}

internal sealed record Refusal(StorageReason Reason, string Subject, Option<int> Index, Option<NodaTime.Duration> RetryAfter = default) {
    internal static Seq<Refusal> Of(Error error)
        => Causes(error).FoldM(static leaf => Seq(leaf switch {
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
            _ => Error.Many(refusals.Map<Error>(static refusal => Fault.Of(refusal.Reason,
                refusal.RetryAfter.Match<object>(Some: delay => new RetryAfter(refusal.Subject, delay), None: () => refusal.Subject), refusal.Index))),
        };

    private static Error Causes(Error error)
        => Unwrap(error) switch {
            ManyErrors many => Error.Many(many.Errors.Map(Causes)),
            StorageFailure failure => Causes(failure.Cause),
            var cause => cause,
        };

    internal static Error Unwrap(Error error)
        => error switch {
            ManyErrors many => Error.Many(many.Errors.Map(Unwrap)),
            _ when error.IsType<StorageFailure>() => error,
            _ => error.Exception.Bind(Unwrapped).IfNone(error),
        };

    private static Option<Error> Unwrapped(Exception thrown)
        => thrown switch {
            ErrorException raised => Some(raised.ToError()),
            { InnerException: { } inner } => Unwrapped(inner),
            _ => None,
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
            HttpRequestException or IOException or SocketException or ObjectDisposedException => Some(StorageReason.Unavailable),
            _ => None,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Reply {
    internal sealed record Void : Reply;
    internal sealed record Flag(bool Value) : Reply, IValueReply<bool>;
    internal sealed record Count(Option<long> Value) : Reply, IValueReply<Option<long>>;
    internal sealed record Revised(Revision Value) : Reply, IValueReply<Revision>;
    internal sealed record Document(Option<Stored<EncodedBytes>> Value) : Reply, IValueReply<Option<Stored<EncodedBytes>>>;
    internal sealed record Documents(Seq<Stored<Unit>> Value) : Reply, IValueReply<Seq<Stored<Unit>>>;
    internal sealed record Entry(Option<(EncodedBytes Value, Revision Revision)> Value) : Reply, IValueReply<Option<(EncodedBytes Value, Revision Revision)>>;
    internal sealed record Strings(Seq<string> Value) : Reply, IValueReply<Seq<string>>;
    internal sealed record Encoded(Seq<EncodedBytes> Value) : Reply, IValueReply<Seq<EncodedBytes>>;
    internal sealed record SchemaSteps(Seq<SchemaStep> Value) : Reply, IValueReply<Seq<SchemaStep>>;
    internal sealed record MaintenanceSteps(Seq<MaintenanceStep> Value) : Reply, IValueReply<Seq<MaintenanceStep>>;
    internal sealed record Receipt(StreamReceipt Value) : Reply, IValueReply<StreamReceipt>;
    internal sealed record Events(Seq<RecordedEvent<EncodedBytes>> Value) : Reply, IValueReply<Seq<RecordedEvent<EncodedBytes>>>;
    internal sealed record Work(WriteOutcome<Guid> Value) : Reply, IValueReply<WriteOutcome<Guid>>;
    internal sealed record Leases(Seq<Lease<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<Lease<EncodedBytes, EncodedBytes>>>;
    internal sealed record WorkItems(Seq<WorkItem<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<WorkItem<EncodedBytes, EncodedBytes>>>;
    internal sealed record Blobs(Seq<BlobMeta> Value) : Reply, IValueReply<Seq<BlobMeta>>;
    internal sealed record File(WriteOutcome<FileReceipt> Value) : Reply, IValueReply<WriteOutcome<FileReceipt>>;
    internal sealed record Link(Uri Value) : Reply, IValueReply<Uri>;
    internal sealed record Stages(Seq<StagedSet> Value) : Reply, IValueReply<Seq<StagedSet>>;
    internal sealed record Hits(Seq<Hit<EncodedBytes>> Value) : Reply, IValueReply<Seq<Hit<EncodedBytes>>>;
    internal sealed record DocumentValues(Seq<Stored<EncodedBytes>> Value) : Reply, IValueReply<Seq<Stored<EncodedBytes>>>;
    internal sealed record LeaseResult(LeaseTransition Value) : Reply, IValueReply<LeaseTransition>;
    internal sealed record WorkSummaries(Seq<WorkItem<Unit, Unit>> Value) : Reply, IValueReply<Seq<WorkItem<Unit, Unit>>>;

    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : class
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(StorageReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

    internal static Fin<Hit<TResult>> Convert<T, TResult>(Hit<T> hit, Func<T, Fin<TResult>> convert) where T : class where TResult : class
        => convert(hit.Value).Map(value => new Hit<TResult>(value, hit.Score, hit.Highlights));
}
