using System.Data;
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
    private static readonly Func<Error, bool> s_contended = Caused(DataReason.Contended);
    private static readonly Func<Error, bool> s_transient = Caused(DataReason.Contended, DataReason.Unavailable, DataReason.Throttled);

    private readonly Option<ExecutionPolicy> _policy;
    private readonly Option<Scope> _ambient;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<Scope> ambient) => (Interpreter, _policy, _ambient) = (interpreter, policy, ambient);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Op<T> op) => op.Plan(Interpreter, _ambient).Map(static _ => unit);

    public IO<T> Run<T>(Op<T> op)
        => _policy.Fold(
            IO.lift(() => op.Plan(Interpreter, _ambient)).Flatten().Flatten(),
            (effect, policy) => policy.Trace.Fold(
                policy.Retry.Filter(_ => _ambient.IsNone).Fold(effect, (once, schedule) => once.RetryWhile(
                    schedule,
                    error => (op.IsAtomic && s_contended(error)) || (op.IsIdempotent && policy.RetryWhen.IfNone(s_transient)(error)))),
                static (retried, source) => source.Span($"{nameof(Store)}.{nameof(Run)}", retried, ActivityKind.Client)));

    public ValueTask DisposeAsync() => _ambient.IsNone ? Interpreter.DisposeAsync() : ValueTask.CompletedTask;

    private static Func<Error, bool> Caused(params Seq<DataReason> reasons) => error => toSeq(error.AsIterable()).Exists(leaf => reasons.Exists(reason => reason.IsCauseOf(leaf)));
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

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan) => IO.lift(() => plan(this)).Flatten().Flatten();

    // --- [DOCUMENTS]

    protected internal virtual Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when) => Refused();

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
        => (where.Traverse(filter => filter.Predicate(Mapping)).As(),
                limit.Traverse(static count => Fault.Unless(count > 0, DataReason.Invalid, (Row: typeof(TRow), Limit: count)).Map(_ => count)).As())
            .Apply(Func<DataConnection, IO<Seq<TRow>>> (predicate, taken) => db => Statement(typeof(TRow), token => taken
                    .Fold(
                        order.Fold(
                            predicate.Fold(db.GetTable<TRow>().AsQueryable(), static (rows, filter) => rows.Where(filter)),
                            static (rows, key) => key.Order switch {
                                SortOrder.Ascending => rows.ThenOrBy(key.Column.Selector),
                                SortOrder.Descending => rows.ThenOrByDescending(key.Column.Selector),
                            }),
                        static (rows, count) => rows.Take(count))
                    .ToArrayAsync(token))
                .Map(static found => toSeq(found)))
            .As()
            .Bind(body => Connected(SqlAccess.Read, None, scope, body));

    protected internal virtual Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => Fault
            .Unless(
                mode is WriteMode.Insert or WriteMode.BulkCopy || Mapping.GetEntityDescriptor(typeof(TRow)).Columns.Any(column => column.IsPrimaryKey && !(column.IsIdentity && mode is WriteMode.Upsert)),
                DataReason.Invalid,
                (Row: typeof(TRow), Mode: mode))
            .Bind(_ => Connected(SqlAccess.Write, Some(IsolationLevel.ReadCommitted), scope, db => rows.IsEmpty ? IO.pure(0L) : Written(db, mode, rows)));

    protected internal virtual Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope) where TRow : class
        => (where.Predicate(Mapping), updates.Traverse(update => update.Assignment(Mapping)).As())
            .Apply(Func<DataConnection, IO<long>> (predicate, assignments) => db => assignments.IsEmpty
                ? IO.pure(0L)
                : Statement(
                        typeof(TRow),
                        token => assignments.Fold(db.GetTable<TRow>().Where(predicate).AsUpdatable(), static (updatable, assign) => assign(updatable)).UpdateAsync(token))
                    .Map(static count => (long)count))
            .As()
            .Bind(body => Connected(SqlAccess.Write, None, scope, body));

    protected internal virtual Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) where TRow : class
        => where.Predicate(Mapping).Bind(predicate => Connected(
            SqlAccess.Write,
            None,
            scope,
            db => Statement(typeof(TRow), token => db.GetTable<TRow>().Where(predicate).DeleteAsync(token)).Map(static count => (long)count)));

    protected internal virtual Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Refused();

    protected internal virtual Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention) => Refused();

    internal virtual Fin<IO<IO<T>>> Connected<T>(SqlAccess access, Option<IsolationLevel> isolation, Option<Scope> scope, Func<DataConnection, IO<T>> body)
        => Connection(scope).Map(open => (scope.IsSome ? open.Bind(body) : useAsync(open).Bind(body).Bracket()).Staged());

    internal virtual IO<long> Written<TRow>(DataConnection db, WriteMode mode, Seq<TRow> rows) where TRow : class
        => (mode, db.DataProvider.SqlProviderFlags.IsUpsertWithMergeLoweringSupported) switch {
            (WriteMode.Insert or WriteMode.BulkCopy, _) => Statement(typeof(TRow), token => db.BulkCopyAsync(
                    new BulkCopyOptions { BulkCopyType = mode is WriteMode.Insert ? BulkCopyType.MultipleRows : BulkCopyType.ProviderSpecific },
                    rows,
                    token))
                .Map(static copied => copied.RowsCopied),
            (WriteMode.Upsert or WriteMode.Merge, true) => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(rows, static spec => spec, token)).Map(static count => (long)count),
            (WriteMode.Update, true) => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(rows, static spec => spec.SkipInsert(), token)).Map(static count => (long)count),
            (WriteMode.Upsert or WriteMode.Merge, false) => Each(rows, (row, token) => db.GetTable<TRow>().UpsertAsync(row, token)),
            (WriteMode.Update, false) => Each(rows, (row, token) => db.UpdateAsync(row, token: token)),
            (WriteMode.Delete, _) => Each(rows, (row, token) => db.DeleteAsync(row, token: token)),
        };

    internal static IO<TResult> Statement<TResult>(Type row, Func<CancellationToken, Task<TResult>> run)
        => IO.liftAsync(env => run(env.Token)).MapFail(error => error.HasException<LinqToDBException>() ? Fault.Of(DataReason.Invalid, row, inner: error) : error);

    private static IO<long> Each<TRow>(Seq<TRow> rows, Func<TRow, CancellationToken, Task<int>> write)
        => rows.MapM(row => Statement(typeof(TRow), token => write(row, token))).Map(static counts => counts.Sum(static count => (long)count));

    // --- [EVENTS]

    protected internal virtual Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class => Refused();

    protected internal virtual Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) where TEvent : class => Refused();

    // --- [QUEUES]

    protected internal virtual Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition) => Refused();

    protected internal virtual Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where) => Refused();

    // --- [BLOBS]

    protected internal virtual Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Refused();

    protected internal virtual Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read) => Refused();

    protected internal virtual Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit) => Refused();

    protected internal virtual Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Refused();

    // --- [STAGES]

    protected internal virtual Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries) => Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest) => Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Refused();

    protected internal virtual Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when) => Refused();

    // --- [SEARCH]

    protected internal virtual Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> RebuildIndex<TRow>() where TRow : class => Refused();

    // --- [CACHE]

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Refused();

    // --- [NOTICES]

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => Refused();

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) => Refused();

    protected internal virtual Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Refused();
}
