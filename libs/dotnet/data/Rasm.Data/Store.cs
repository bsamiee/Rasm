using System.Diagnostics;
using System.Runtime.CompilerServices;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Telemetry;
using Rasm.Traversals;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default);

public abstract record StoreAddress {
    public IO<Store> Open(IO<Instant> now, Option<ExecutionPolicy> policy = default) => Connect(now).Map(interpreter => new Store(interpreter, policy, None));

    public IO<T> Use<T>(IO<Instant> now, Func<Store, IO<T>> body, Option<ExecutionPolicy> policy = default) => useAsync(Open(now, policy)).Bind(body).Bracket();

    protected internal abstract IO<StoreInterpreter> Connect(IO<Instant> now);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store : IAsyncDisposable {
    private static readonly Func<Error, bool> s_transient = static error => toSeq(error.Filter<Fault<DataReason>>().AsIterable())
        .Exists(static leaf => leaf is Fault<DataReason> { Reason: var reason } && reason.Exists(static held => held == DataReason.Unavailable || held == DataReason.Throttled));

    private readonly Option<ExecutionPolicy> _policy;
    private readonly Option<Scope> _ambient;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<Scope> ambient)
        => (Interpreter, _policy, _ambient) = (interpreter, policy, ambient);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Op<T> op) => op.Plan(Interpreter, _ambient).Map(static _ => unit);

    public IO<T> Run<T>(Op<T> op)
        => _policy.Fold(
            IO.lift(() => op.Plan(Interpreter, _ambient)).Flatten().Flatten(),
            (effect, policy) => policy.Trace.Fold(
                policy.Retry.Filter(_ => op.IsIdempotent && _ambient.IsNone).Fold(effect, (once, schedule) => once.RetryWhile(schedule, policy.RetryWhen.IfNone(s_transient))),
                static (retried, source) => source.Span($"{nameof(Store)}.{nameof(Run)}", retried, ActivityKind.Client)));

    public ValueTask DisposeAsync() => _ambient.IsNone ? Interpreter.DisposeAsync() : ValueTask.CompletedTask;
}

public abstract class StoreInterpreter(IO<Instant> now) : IAsyncDisposable {

    // --- [LIFECYCLE]

    protected IO<Instant> Now { get; } = now;

    public virtual ValueTask DisposeAsync() {
        GC.SuppressFinalize(this);
        return ValueTask.CompletedTask;
    }

    private Fault<DataReason> Refused([CallerMemberName] string hook = "") => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Hook: hook));

    // --- [SCOPES]

    protected internal virtual Fin<Unit> Accepts(Scope scope) => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope));

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(() => plan(this)).Flatten().Flatten();

    // --- [DOCUMENTS]

    protected internal virtual Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit) => Refused();

    // --- [VALUES]

    protected internal virtual Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Refused();

    protected internal virtual Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit) => Refused();

    // --- [ROWS]

    protected internal virtual MappingSchema Mapping => MappingSchema.Default;

    protected internal virtual Fin<IO<DataConnection>> Connection(Option<Scope> scope) => Refused();

    protected internal virtual Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) where TRow : class
        => SelectOn(Mapping, where, order, limit).Bind(body => Connected(scope, body));

    protected internal virtual Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => WriteOn(mode, rows).Bind(body => Connected(scope, body));

    protected internal virtual Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope) where TRow : class
        => UpdateOn(Mapping, where, updates).Bind(body => Connected(scope, body));

    protected internal virtual Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) where TRow : class
        => DeleteOn(Mapping, where).Bind(body => Connected(scope, body));

    protected internal virtual Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Refused();

    protected static Fin<Func<DataConnection, IO<Seq<TRow>>>> SelectOn<TRow>(MappingSchema mapping, Option<Filter<TRow>> where,
        Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit) where TRow : class
        => (where.Traverse(filter => filter.Predicate(mapping)).As(),
                limit.Traverse(static count => Fault.Unless(count > 0, DataReason.Invalid, (Row: typeof(TRow), Limit: count)).Map(_ => count)).As())
            .Apply(Func<DataConnection, IO<Seq<TRow>>> (predicate, taken) => db => Statement(typeof(TRow), token => taken
                    .Fold(
                        order.Fold(
                            predicate.Fold(db.GetTable<TRow>().AsQueryable(), static (rows, filter) => rows.Where(filter)),
                            static (rows, key) => key.Order switch {
                                SortOrder.Ascending => rows.ThenOrBy(row => Sql.Property<object>(row, key.Column.MemberName)),
                                SortOrder.Descending => rows.ThenOrByDescending(row => Sql.Property<object>(row, key.Column.MemberName)),
                            }),
                        static (rows, count) => rows.Take(count))
                    .ToArrayAsync(token))
                .Map(static found => toSeq(found)))
            .As();

    protected static Fin<Func<DataConnection, IO<long>>> WriteOn<TRow>(WriteMode mode, Seq<TRow> rows) where TRow : class
        => Fin.Succ<Func<DataConnection, IO<long>>>(db => (mode, rows.IsEmpty) switch {
            (_, true) => IO.pure(0L),
            (WriteMode.Insert, false) => Statement(typeof(TRow), token => db.BulkCopyAsync(new BulkCopyOptions { BulkCopyType = BulkCopyType.MultipleRows }, rows, token))
                .Map(static copied => copied.RowsCopied),
            (WriteMode.BulkCopy, false) => Statement(typeof(TRow), token => db.BulkCopyAsync(new BulkCopyOptions { BulkCopyType = BulkCopyType.ProviderSpecific }, rows, token))
                .Map(static copied => copied.RowsCopied),
            (WriteMode.Upsert, false) => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(rows, static spec => spec, token))
                .Map(static count => (long)count),
            (WriteMode.Update, false) => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(rows, static spec => spec.SkipInsert(), token))
                .Map(static count => (long)count),
            (WriteMode.Merge, false) => Statement(
                    typeof(TRow),
                    token => db.GetTable<TRow>().Merge().Using(rows).OnTargetKey().UpdateWhenMatched().InsertWhenNotMatched().MergeAsync(token))
                .Map(static count => (long)count),
            (WriteMode.Delete, false) => rows
                .MapM(row => Statement(typeof(TRow), token => db.DeleteAsync(row, token: token)))
                .Map(static counts => counts.Sum(static count => (long)count)),
        });

    protected static Fin<Func<DataConnection, IO<long>>> UpdateOn<TRow>(MappingSchema mapping, Filter<TRow> where, Seq<FieldUpdate<TRow>> updates) where TRow : class
        => (where.Predicate(mapping), updates.Traverse(update => update.Assignment(mapping)).As())
            .Apply(Func<DataConnection, IO<long>> (predicate, assignments) => db => assignments.IsEmpty
                ? IO.pure(0L)
                : Statement(
                        typeof(TRow),
                        token => assignments.Fold(db.GetTable<TRow>().Where(predicate).AsUpdatable(), static (updatable, assign) => assign(updatable)).UpdateAsync(token))
                    .Map(static count => (long)count))
            .As();

    protected static Fin<Func<DataConnection, IO<long>>> DeleteOn<TRow>(MappingSchema mapping, Filter<TRow> where) where TRow : class
        => where.Predicate(mapping).Map(Func<DataConnection, IO<long>> (predicate) => db => Statement(
                typeof(TRow),
                token => db.GetTable<TRow>().Where(predicate).DeleteAsync(token))
            .Map(static count => (long)count));

    internal Fin<IO<IO<T>>> Connected<T>(Option<Scope> scope, Func<DataConnection, IO<T>> body)
        => Connection(scope).Map(open => (scope.IsSome ? open.Bind(body) : useAsync(open).Bind(body).Bracket()).Staged());

    internal static IO<TResult> Statement<TResult>(Type row, Func<CancellationToken, Task<TResult>> run)
        => IO.liftAsync(env => run(env.Token)).MapFail(error => error.HasException<LinqToDBException>() ? Fault.Of(DataReason.Invalid, row, inner: error) : error);

    // --- [EVENTS]

    protected internal virtual Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class
        => Refused();

    protected internal virtual Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) where TEvent : class
        => Refused();

    // --- [QUEUES]

    protected internal virtual Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Refused();

    protected internal virtual Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Refused();

    protected internal virtual Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Refused();

    // --- [BLOBS]

    protected internal virtual Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Refused();

    protected internal virtual Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read) => Refused();

    protected internal virtual Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit) => Refused();

    protected internal virtual Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Refused();

    // --- [STAGES]

    protected internal virtual Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest) => Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Refused();

    protected internal virtual Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when) => Refused();

    // --- [SEARCH]

    protected internal virtual Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class
        => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> RebuildIndex<TRow>() where TRow : class => Refused();

    // --- [CACHE]

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy)
        => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Refused();

    // --- [NOTICES]

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => Refused();

    protected internal virtual Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Refused();
}
