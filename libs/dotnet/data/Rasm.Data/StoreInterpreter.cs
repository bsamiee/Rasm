using LinqToDB.Data;
using NodaTime;
using Rasm.Data.Blobs;
using Rasm.Data.Caching;
using Rasm.Data.Documents;
using Rasm.Data.Events;
using Rasm.Data.Notices;
using Rasm.Data.Queues;
using Rasm.Data.Records;
using Rasm.Data.Search;

namespace Rasm.Data;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class StoreInterpreter(IO<Instant> now) : IAsyncDisposable {

    // --- [LIFECYCLE]

    protected IO<Instant> Now { get; } = now;

    protected static Fin<IO<IO<TResult>>> Unsupported<TResult>(object subject) => Fault.Of(DataReason.Unsupported, subject);

    public virtual ValueTask DisposeAsync() {
        GC.SuppressFinalize(this);
        return ValueTask.CompletedTask;
    }

    // --- [SCOPES]

    protected internal virtual Fin<Unit> Accepts(Scope scope) => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope));

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(() => plan(this)).Bind(static stage => stage).Bind(static read => read);

    // --- [DOCUMENTS]

    protected internal virtual Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key, Option<int> maxVersion)
        => Unsupported<Option<Stored<EncodedBytes>>>((GetType(), nameof(GetDocument)));

    protected internal virtual Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Unsupported<Revision>((GetType(), nameof(PutDocument)));

    protected internal virtual Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Unsupported<bool>((GetType(), nameof(DeleteDocument)));

    protected internal virtual Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Unsupported<Seq<Stored<Unit>>>((GetType(), nameof(ListDocuments)));

    // --- [VALUES]

    protected internal virtual Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string scope, string key)
        => Unsupported<Option<EncodedBytes>>((GetType(), nameof(GetValue)));

    protected internal virtual Fin<IO<IO<Unit>>> SetValue(string scope, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Unsupported<Unit>((GetType(), nameof(SetValue)));

    protected internal virtual Fin<IO<IO<bool>>> RemoveValue(string scope, string key, Option<Precondition> when)
        => Unsupported<bool>((GetType(), nameof(RemoveValue)));

    protected internal virtual Fin<IO<IO<Seq<string>>>> ScanValues(string scope, Option<string> prefix, Option<int> limit)
        => Unsupported<Seq<string>>((GetType(), nameof(ScanValues)));

    // --- [ROWS]

    protected internal virtual Fin<IO<DataConnection>> Connection(Option<Scope> scope) => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Hook: nameof(Connection)));

    protected internal virtual Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) where TRow : class
        => TableRows.Select(Connection(scope), scope, where, order, limit);

    protected internal virtual Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => TableRows.Write(Connection(scope), scope, mode, rows);

    protected internal virtual Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope) where TRow : class
        => TableRows.Update(Connection(scope), scope, where, updates);

    protected internal virtual Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) where TRow : class
        => TableRows.Delete(Connection(scope), scope, where);

    protected internal virtual Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Unsupported<Seq<SchemaStep>>((GetType(), nameof(Reconcile)));

    // --- [EVENTS]

    protected internal virtual Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class
        => Unsupported<StreamReceipt>((GetType(), nameof(AppendEvents)));

    protected internal virtual Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) where TEvent : class
        => Unsupported<Seq<RecordedEvent<TEvent>>>((GetType(), nameof(ReadEvents)));

    // --- [QUEUES]

    protected internal virtual Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Unsupported<WriteOutcome<WorkId>>((GetType(), nameof(Enqueue)));

    protected internal virtual Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Unsupported<Option<Lease<EncodedBytes, EncodedBytes>>>((GetType(), nameof(Lease)));

    protected internal virtual Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Unsupported<LeaseOutcome>((GetType(), nameof(UpdateLease)));

    protected internal virtual Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Unsupported<bool>((GetType(), nameof(Release)));

    protected internal virtual Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Unsupported<Seq<WorkItem<EncodedBytes, EncodedBytes>>>((GetType(), nameof(Inspect)));

    // --- [BLOBS]

    protected internal virtual Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Unsupported<Option<BlobMeta>>((GetType(), nameof(HeadBlob)));

    protected internal virtual Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Unsupported<Option<(BlobMeta Meta, Stream Content)>>((GetType(), nameof(ReadBlob)));

    protected internal virtual Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Unsupported<WriteOutcome<FileReceipt>>((GetType(), nameof(WriteBlob)));

    protected internal virtual Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when) => Unsupported<bool>((GetType(), nameof(DeleteBlob)));

    protected internal virtual Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit) => Unsupported<Seq<BlobMeta>>((GetType(), nameof(ListBlobs)));

    protected internal virtual Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Unsupported<Uri>((GetType(), nameof(PresignBlob)));

    // --- [STAGES]

    protected internal virtual Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Unsupported<StageManifest>((GetType(), nameof(PrepareStage)));

    protected internal virtual Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Unsupported<StageManifest>((GetType(), nameof(SealStage)));

    protected internal virtual Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Unsupported<StageManifest>((GetType(), nameof(CommitStage)));

    protected internal virtual Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Unsupported<Unit>((GetType(), nameof(DiscardStage)));

    protected internal virtual Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when)
        => Unsupported<Seq<StageManifest>>((GetType(), nameof(RecoverStages)));

    // --- [SEARCH]

    protected internal virtual Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class
        => Unsupported<Seq<Hit<TRow>>>((GetType(), nameof(QueryIndex)));

    protected internal virtual Fin<IO<IO<Unit>>> RebuildIndex<TRow>() where TRow : class => Unsupported<Unit>((GetType(), nameof(RebuildIndex)));

    // --- [CACHE]

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy)
        => Unsupported<TValue>((GetType(), nameof(GetOrAdd)));

    protected internal virtual Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Unsupported<Unit>((GetType(), nameof(EvictKey)));

    protected internal virtual Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Unsupported<Unit>((GetType(), nameof(EvictTag)));

    // --- [NOTICES]

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Unsupported<Source<ChangeNotice>>((GetType(), nameof(Watch)));

    protected internal virtual Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Unsupported<Option<long>>((GetType(), nameof(Publish)));
}
