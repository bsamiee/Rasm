using System.Globalization;
using Nerdbank.MessagePack;
using Rasm.Storage.Caching;
using Rasm.Storage.Digests;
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
    bool IReplyContract.Accepts(Reply reply) => reply is TReply;

    public Command Payload => (Command)this;

    public TReply? Read(Reply reply) => reply as TReply;
}

internal interface IRegisteredCommand {
    public string Type { get; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StreamRequest {
    internal sealed record ReadBlob(string Key, BlobRead Read, Option<Revision> Revision = default) : StreamRequest;

    internal sealed record WriteBlob(BlobTarget Target, BlobHeaders Headers, Option<Precondition> When, bool RequireTerminator = false) : StreamRequest;

    internal sealed record Watch(string Channel, Option<string> Prefix) : StreamRequest;

    internal sealed record Follow(string Subscriber, Seq<string> Channels) : StreamRequest;

    internal sealed record Subscribe(string Channel, Option<string> Prefix) : StreamRequest;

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

    internal sealed record SelectRows(string Type, Option<FilterExpression> Where, Seq<(string Column, SortOrder Order)> Order, Option<int> Limit) : Command, ICommand<Reply.Encoded>, IRegisteredCommand;

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command, ICommand<Reply.Count>, IRegisteredCommand;

    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command, ICommand<Reply.Count>, IRegisteredCommand;

    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command, ICommand<Reply.Count>, IRegisteredCommand;

    internal sealed record Reconcile(SchemaMode Mode) : Command, ICommand<Reply.SchemaSteps>;

    internal sealed record Maintain(MaintenanceMode Mode, Retention Retention) : Command, ICommand<Reply.MaintenanceSteps>;

    internal sealed record AppendEvents(string Type, StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags) : Command, ICommand<Reply.Receipt>, IRegisteredCommand;

    internal sealed record ReadEvents(string Type, Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit) : Command, ICommand<Reply.Events>, IRegisteredCommand;

    internal sealed record Enqueue(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<Dedupe> Dedupe)
        : Command, ICommand<Reply.Work>;

    internal sealed record Lease(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition) : Command, ICommand<Reply.Leases>;

    internal sealed record UpdateLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command, ICommand<Reply.LeaseStatus>;

    internal sealed record Release(string Queue, WorkId Id, ReleaseAction Action) : Command, ICommand<Reply.Flag>;

    internal sealed record Inspect(string Queue, WorkFilter Where) : Command, ICommand<Reply.WorkItems>;

    internal sealed record HeadBlob(string Key) : Command, ICommand<Reply.Blobs>;

    internal sealed record WriteBlob(BlobTarget Target, ReadOnlyMemory<byte> Data, BlobHeaders Headers, Option<Precondition> When) : Command, ICommand<Reply.File>;

    internal sealed record CopyBlob(BlobTarget Target, string SourceKey, BlobHeaders Headers, Option<Precondition> When) : Command, ICommand<Reply.File>;

    internal sealed record DeleteBlob(string Key, Option<Precondition> When) : Command, ICommand<Reply.Flag>;

    internal sealed record ListBlobs(Page Page) : Command, ICommand<Reply.Blobs>;

    internal sealed record PresignBlob(string Key, PresignMethod Method, NodaTime.Duration Expiry) : Command, ICommand<Reply.Link>;

    internal sealed record PrepareStage(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries) : Command, ICommand<Reply.Manifests>;

    internal sealed record SealStage(Guid StageId, string Prefix, DigestKind Digest) : Command, ICommand<Reply.Manifests>;

    internal sealed record CommitStage(Guid StageId, string Prefix, Option<Precondition> When) : Command, ICommand<Reply.Manifests>;

    internal sealed record DiscardStage(Guid StageId, string Prefix) : Command, ICommand<Reply.Void>;

    internal sealed record RecoverStages(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When, Option<Guid> Stage) : Command, ICommand<Reply.Manifests>;

    internal sealed record QueryIndex(string Type, SearchMode Mode, Option<FilterExpression> Filter, int Limit) : Command, ICommand<Reply.Hits>, IRegisteredCommand;

    internal sealed record RebuildIndex(string Type) : Command, ICommand<Reply.Void>, IRegisteredCommand;

    internal sealed record EvictKey(string Region, string Key) : Command, ICommand<Reply.Void>;

    internal sealed record EvictTag(string Region, string Tag) : Command, ICommand<Reply.Void>;

    internal sealed record Publish(string Channel, string Message) : Command, ICommand<Reply.Count>;

    internal sealed record ListDocumentValues(string Collection, Page Page) : Command, ICommand<Reply.DocumentValues>;

    internal sealed record SelectRowsSeek(
        string Type,
        Option<FilterExpression> Where,
        Seq<(string Column, SortOrder Order, NullOrder Nulls)> Order,
        Option<Seq<(string Column, Option<FilterValue> Value)>> After,
        Option<int> Limit) : Command, ICommand<Reply.Encoded>, IRegisteredCommand;

    internal sealed record CountRows(string Type, Option<FilterExpression> Where) : Command, ICommand<Reply.Count>, IRegisteredCommand;

    internal sealed record ExistsRows(string Type, Option<FilterExpression> Where) : Command, ICommand<Reply.Flag>, IRegisteredCommand;

    internal sealed record LeaseBounded(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition, Option<int> MaxActive) : Command, ICommand<Reply.Leases>;

    internal sealed record ApplyLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command, ICommand<Reply.LeaseResult>;

    internal sealed record InspectSummary(string Queue, WorkFilter Where) : Command, ICommand<Reply.WorkSummaries>;

    internal sealed record RemoveCacheKey(string Region, string Key, CacheRemoval Mode) : Command, ICommand<Reply.Void>;

    internal sealed record EvictTags(string Region, Seq<string> Tags) : Command, ICommand<Reply.Void>;

    internal sealed record PreparePublication(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries, StagePointer Pointer) : Command, ICommand<Reply.Manifests>;

    internal sealed record CommitPublication(Guid StageId, string Prefix, Option<Precondition> When) : Command, ICommand<Reply.Manifests>;

    internal sealed record RecoverPublications(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When, Option<Guid> Stage) : Command, ICommand<Reply.Manifests>;

    internal sealed record LookupStage(Guid StageId, string Prefix) : Command, ICommand<Reply.Manifests>;

    internal (StoreCapabilities Capability, WireFeatures Feature, Option<FilterExpression> Filter) Requirements => this switch {
        GetDocument or PutDocument or ListDocuments => (StoreCapabilities.Documents, WireFeatures.None, None),
        ListDocumentValues => (StoreCapabilities.Documents, WireFeatures.ListDocumentValues, None),
        DeleteDocument => (StoreCapabilities.DeleteDocument, WireFeatures.None, None),
        GetValue or SetValue or RemoveValue or ScanValues => (StoreCapabilities.Values, WireFeatures.None, None),
        SelectRows { Where: var where } => (StoreCapabilities.Rows, WireFeatures.None, where),
        SelectRowsSeek { Where: var where } => (StoreCapabilities.Rows, WireFeatures.RecordQueries, where),
        CountRows { Where: var where } => (StoreCapabilities.Rows, WireFeatures.RecordQueries, where),
        ExistsRows { Where: var where } => (StoreCapabilities.Rows, WireFeatures.RecordQueries, where),
        WriteRows or Reconcile => (StoreCapabilities.Rows, WireFeatures.None, None),
        UpdateRows { Where: var where } => (StoreCapabilities.MutateRows, WireFeatures.None, Some(where)),
        DeleteRows { Where: var where } => (StoreCapabilities.MutateRows, WireFeatures.None, Some(where)),
        Maintain => (StoreCapabilities.Maintain, WireFeatures.None, None),
        AppendEvents or ReadEvents => (StoreCapabilities.Events, WireFeatures.None, None),
        LeaseBounded or ApplyLease or InspectSummary or UpdateLease { Action: LeaseAction.Checkpoint { Extension.IsSome: true } }
            or Inspect { Where: { Partition.IsSome: true } or { Statuses.IsEmpty: false } } => (StoreCapabilities.Queues, WireFeatures.WorkControls, None),
        Enqueue or Lease or UpdateLease or Release or Inspect => (StoreCapabilities.Queues, WireFeatures.None, None),
        HeadBlob or WriteBlob or CopyBlob or DeleteBlob or ListBlobs => (StoreCapabilities.Blobs, WireFeatures.None, None),
        PresignBlob => (StoreCapabilities.PresignBlob, WireFeatures.None, None),
        PreparePublication or LookupStage or CommitPublication or RecoverPublications => (StoreCapabilities.Stages, WireFeatures.StagePublication, None),
        PrepareStage or SealStage or CommitStage or DiscardStage or RecoverStages => (StoreCapabilities.Stages, WireFeatures.None, None),
        QueryIndex { Filter: var where } => (StoreCapabilities.Search, WireFeatures.None, where),
        RebuildIndex => (StoreCapabilities.Search, WireFeatures.None, None),
        RemoveCacheKey or EvictTags => (StoreCapabilities.Cache, WireFeatures.CacheControl, None),
        EvictKey or EvictTag => (StoreCapabilities.Cache, WireFeatures.None, None),
        Publish => (StoreCapabilities.Publish, WireFeatures.None, None),
    };

    internal bool Writes => this is not (GetDocument or ListDocuments or ListDocumentValues or GetValue or ScanValues
        or SelectRows or SelectRowsSeek or CountRows or ExistsRows or ReadEvents or Inspect or InspectSummary or HeadBlob or ListBlobs
        or PresignBlob or LookupStage or QueryIndex or Reconcile { Mode: SchemaMode.PlanOnly } or Maintain { Mode: MaintenanceMode.Inspect });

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
            HttpRequestException or IOException => Some(StorageReason.Unavailable),
            _ => None,
        };
}

internal interface IValueReply<out TValue> {
    public TValue Value { get; }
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

    internal sealed record Work(WriteOutcome<WorkId> Value) : Reply, IValueReply<WriteOutcome<WorkId>>;

    internal sealed record Leases(Seq<Lease<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<Lease<EncodedBytes, EncodedBytes>>>;

    internal sealed record LeaseStatus(LeaseOutcome Value) : Reply, IValueReply<LeaseOutcome>;

    internal sealed record WorkItems(Seq<WorkItem<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<WorkItem<EncodedBytes, EncodedBytes>>>;

    internal sealed record Blobs(Seq<BlobMeta> Value) : Reply, IValueReply<Seq<BlobMeta>>;

    internal sealed record File(WriteOutcome<FileReceipt> Value) : Reply, IValueReply<WriteOutcome<FileReceipt>>;

    internal sealed record Link(Uri Value) : Reply, IValueReply<Uri>;

    internal sealed record Manifests(Seq<StageManifest> Value) : Reply, IValueReply<Seq<StageManifest>>;

    internal sealed record Hits(Seq<Hit<EncodedBytes>> Value) : Reply, IValueReply<Seq<Hit<EncodedBytes>>>;

    internal sealed record DocumentValues(Seq<Stored<EncodedBytes>> Value) : Reply, IValueReply<Seq<Stored<EncodedBytes>>>;

    internal sealed record LeaseResult(LeaseTransition Value) : Reply, IValueReply<LeaseTransition>;

    internal sealed record WorkSummaries(Seq<WorkSummary> Value) : Reply, IValueReply<Seq<WorkSummary>>;

    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : class
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(StorageReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

    internal static Fin<Hit<TResult>> Convert<T, TResult>(Hit<T> hit, Func<T, Fin<TResult>> convert) where T : class where TResult : class
        => convert(hit.Value).Map(value => new Hit<TResult>(value, hit.Score, hit.Highlights));
}
