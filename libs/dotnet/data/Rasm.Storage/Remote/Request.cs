using Rasm.Storage.Caching;
using Rasm.Storage.Digests;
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

// --- [MODELS] --------------------------------------------------------------------------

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
}
