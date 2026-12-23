using System.Collections.Generic;
using System.Data;
using System.Runtime.CompilerServices;
using LinqToDB;
using NodaTime;
using Rasm.Storage.Caching;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum StoreCapabilities {
    None = 0,
    ReadTransaction = 1 << 0,
    WriteTransaction = 1 << 1,
    Batch = 1 << 2,
    InteractiveTransaction = 1 << 3,
    Documents = 1 << 4,
    DeleteDocument = 1 << 5,
    Values = 1 << 6,
    Rows = 1 << 7,
    MutateRows = 1 << 8,
    Maintain = 1 << 9,
    Events = 1 << 10,
    Queues = 1 << 11,
    Blobs = 1 << 12,
    PresignBlob = 1 << 13,
    Stages = 1 << 14,
    Search = 1 << 15,
    Cache = 1 << 16,
    LocalCache = 1 << 17,
    Watch = 1 << 18,
    Follow = 1 << 19,
    Publish = 1 << 20,
    BatchMatching = 1 << 21,
    BatchStreams = 1 << 22,
    StreamRows = 1 << 23,
    StreamInserts = 1 << 24,
    ReadyWatch = 1 << 25,
}

public abstract class StoreInterpreter(IO<Instant> now) : IAsyncDisposable {
    protected IO<Instant> Now { get; } = now;

    protected internal virtual StoreCapabilities Capabilities => StoreCapabilities.None;

    protected internal virtual bool AcceptsDocumentBatchMatching => Capabilities.HasFlag(StoreCapabilities.BatchMatching);

    public virtual ValueTask DisposeAsync() {
        GC.SuppressFinalize(this);
        return ValueTask.CompletedTask;
    }

    private Fault<StorageReason> Refused([CallerMemberName] string hook = "") => Fault.Of(StorageReason.Unsupported, (Engine: GetType(), Hook: hook));

    // --- [SCOPES]

    internal virtual StoreInterpreter ForScopeCheck(Scope scope) => this;

    protected internal virtual Fin<Unit> Accepts(Scope scope)
        => Fault.Unless(
            scope switch {
                Scope.ReadTransaction => Capabilities.HasFlag(StoreCapabilities.ReadTransaction),
                Scope.WriteTransaction => Capabilities.HasFlag(StoreCapabilities.WriteTransaction),
                Scope.Batch => Capabilities.HasFlag(StoreCapabilities.Batch),
            },
            StorageReason.Unsupported,
            (Engine: GetType(), Scope: scope));

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => scope switch {
            Scope.Batch => IO.lift(() => plan(this)).Bind(static held => held.Run()),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Refused()),
        };

    protected internal virtual Fin<Execution<TResult>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work) => Refused();

    protected internal virtual Fin<Execution<TResult>> RunSavepoint<TResult>(Func<StoreInterpreter, IO<TResult>> work) => Refused();

    // --- [DOCUMENTS]

    protected internal virtual Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key) => Refused();

    protected internal virtual Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when) => Refused();

    protected internal virtual Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page) => Refused();

    protected internal virtual Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => ListDocuments(collection, page).Map(plan => plan.Then(listed => listed.ChooseM(item =>
            IO.lift(() => GetDocument(collection, item.Key)).Bind(static get => get.Run()))));

    // --- [VALUES]

    protected internal virtual Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key) => Refused();

    protected internal virtual Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry) => Refused();

    protected internal virtual Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page) => Refused();

    // --- [ROWS]

    protected internal virtual Fin<Execution<Seq<TRow>>> SelectRows<TRow>(RowQuery<TRow> query, Option<Scope> scope)
        where TRow : class => Refused();

    protected internal virtual Fin<Execution<long>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<Execution<bool>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<Execution<Seq<TResult>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope) => Refused();

    protected internal virtual Fin<Execution<TResult>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope) => Refused();

    protected internal virtual Fin<Execution<long>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<Execution<long>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<Execution<long>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<Execution<long>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) where TRow : class => Refused();

    // --- [MAINTENANCE]

    protected internal virtual Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode) => Refused();

    protected internal virtual Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention) => Refused();

    // --- [EVENTS]

    protected internal virtual Fin<Execution<StreamReceipt>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class => Refused();

    protected internal virtual Fin<Execution<Seq<RecordedEvent<TEvent>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) where TEvent : class => Refused();

    // --- [QUEUES]

    protected internal virtual Fin<Execution<WriteOutcome<WorkId>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe) => Refused();

    protected internal virtual Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive) => Refused();

    protected internal virtual Fin<Execution<LeaseTransition>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action) => Refused();

    protected internal virtual Fin<Execution<bool>> Release(string queue, WorkId id, ReleaseAction action) => Refused();

    protected internal virtual Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter where) => Refused();

    protected internal virtual Fin<Execution<Seq<WorkSummary>>> InspectSummary(string queue, WorkFilter where)
        => Inspect(queue, where).Map(static plan => plan.Map(static items => items.Map(static item => new WorkSummary(
            item.Id,
            item.Partition,
            item.Status,
            item.Checkpoint.IsSome,
            item.Owner,
            item.HeartbeatAt,
            item.Attempts,
            item.MaxAttempts,
            item.Priority,
            item.VisibleAt,
            item.UpdatedAt,
            item.Detail)).Strict()));

    // --- [BLOBS]

    protected internal virtual Fin<Execution<Option<BlobMeta>>> HeadBlob(string key) => Refused();

    protected internal virtual Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default) => Refused();

    protected internal virtual Fin<Execution<WriteOutcome<FileReceipt>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when) => Refused();

    protected internal virtual Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page) => Refused();

    protected internal virtual Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter) => Refused();

    protected internal virtual Fin<Execution<Uri>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Refused();

    // --- [STAGES]

    protected internal virtual StageBackend? Staging => null;

    protected internal virtual Fin<Execution<StageManifest>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries,
        Option<StagePointer> pointer = default) => Staging?.Prepare(stageId, prefix, entries, pointer) ?? Refused();

    protected internal virtual Fin<Execution<Option<StageManifest>>> LookupStage(Guid stageId, string prefix) => Staging?.Lookup(stageId, prefix) ?? Refused();

    protected internal virtual Fin<Execution<StageManifest>> SealStage(Guid stageId, string prefix, DigestKind digest) => Staging?.Seal(stageId, prefix, digest) ?? Refused();

    protected internal virtual Fin<Execution<StageManifest>> CommitStage(Guid stageId, string prefix, Option<Precondition> when) => Staging?.Commit(stageId, prefix, when) ?? Refused();

    protected internal virtual Fin<Execution<Unit>> DiscardStage(Guid stageId, string prefix) => Staging?.Discard(stageId, prefix) ?? Refused();

    protected internal virtual Fin<Execution<Seq<StageManifest>>> RecoverStages(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, Option<Guid> stage)
        => Staging?.Recover(prefix, staleAfter, when, Now, stage) ?? Refused();

    // --- [SEARCH]

    protected internal virtual Fin<Execution<Seq<Hit<TRow>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class => Refused();

    protected internal virtual Fin<Execution<Unit>> RebuildIndex<TRow>() where TRow : class => Refused();

    // --- [CACHE]

    protected internal virtual Fin<Execution<CacheLookup<TValue>>> LookupCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, bool allowStale)
        where TKey : notnull => Refused();

    protected internal virtual Fin<Execution<TValue>> GetOrAddCache<TKey, TValue>(
        CacheEntry<TKey, TValue> entry, Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy)
        where TKey : notnull => Refused();

    protected internal virtual Fin<Execution<Unit>> SetCache<TKey, TValue>(CacheEntry<TKey, TValue> entry, TValue value, Option<CacheEntryPolicy> policy)
        where TKey : notnull => Refused();

    protected internal virtual Fin<Execution<Unit>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode) where TKey : notnull => Refused();

    protected internal virtual Fin<Execution<Unit>> EvictTags(string region, Seq<string> tags) => Refused();

    protected internal virtual Fin<Execution<Unit>> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull => Refused();

    // --- [NOTICES]

    protected internal virtual Fin<Execution<Source<ChangeNotice>>> Watch(string channel, Option<string> prefix)
        => OpenWatch(channel, prefix).Map(static plan => Execution.Direct(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, WatchSubscription>(useAsync(plan.Run()))
            .Bind(static subscription => subscription.Notices.runSource)))));

    protected internal virtual Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix) => Refused();

    protected internal virtual Fin<Execution<Source<ChangeNotice>>> Follow(string subscriber, Seq<string> channels) => Refused();

    protected internal virtual Fin<Execution<Option<long>>> Publish(string channel, string message) => Refused();
}
