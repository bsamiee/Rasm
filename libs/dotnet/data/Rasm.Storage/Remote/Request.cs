using Rasm.Storage.Caching;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Remote;

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StreamRequest {
    internal sealed record ReadBlob(string Key, BlobRead Read) : StreamRequest;

    internal sealed record WriteBlob(BlobTarget Target, BlobHeaders Headers, Option<Precondition> When, bool RequireTerminator = false) : StreamRequest;

    internal sealed record Watch(string Channel, Option<string> Prefix) : StreamRequest;

    internal sealed record Follow(string Subscriber, Seq<string> Channels) : StreamRequest;

    internal sealed record Subscribe(string Channel, Option<string> Prefix) : StreamRequest;
}

internal interface IRegisteredCommand {
    public string Type { get; }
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

    internal sealed record SelectRows(string Type, Option<FilterExpression> Where, Seq<(string Column, SortOrder Order)> Order, Option<int> Limit) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command, IRegisteredCommand;

    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Some(Where);
    }

    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Some(Where);
    }

    internal sealed record Reconcile(SchemaMode Mode) : Command;

    internal sealed record Maintain(MaintenanceMode Mode, Retention Retention) : Command;

    internal sealed record AppendEvents(string Type, StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags) : Command, IRegisteredCommand;

    internal sealed record ReadEvents(string Type, Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit) : Command, IRegisteredCommand;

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

    internal sealed record QueryIndex(string Type, SearchMode Mode, Option<FilterExpression> Filter, int Limit) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Filter;
    }

    internal sealed record RebuildIndex(string Type) : Command, IRegisteredCommand;

    internal sealed record EvictKey(string Region, string Key) : Command;

    internal sealed record EvictTag(string Region, string Tag) : Command;

    internal sealed record Publish(string Channel, string Message) : Command;

    internal sealed record ListDocumentValues(string Collection, Page Page) : Command;

    internal sealed record SelectRowsSeek(
        string Type,
        Option<FilterExpression> Where,
        Seq<(string Column, SortOrder Order, NullOrder Nulls)> Order,
        Option<Seq<(string Column, Option<FilterValue> Value)>> After,
        Option<int> Limit) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record CountRows(string Type, Option<FilterExpression> Where) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record ExistsRows(string Type, Option<FilterExpression> Where) : Command, IRegisteredCommand {
        protected override Option<FilterExpression> Predicate() => Where;
    }

    internal sealed record LeaseBounded(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition, Option<int> MaxActive) : Command;

    internal sealed record ApplyLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command;

    internal sealed record InspectSummary(string Queue, WorkFilter Where) : Command;

    internal sealed record RemoveCacheKey(string Region, string Key, CacheRemoval Mode) : Command;

    internal sealed record EvictTags(string Region, Seq<string> Tags) : Command;
}
