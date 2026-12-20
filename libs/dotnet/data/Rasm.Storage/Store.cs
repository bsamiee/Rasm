using System.Collections.Generic;
using System.Data;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using LinqToDB;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Page(Option<string> Prefix = default, Option<string> After = default, Option<int> Limit = default) {
    public IEnumerable<TRow> Ordered<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal) {
        StringComparer comparer = StringComparer.FromComparison(comparison);
        return rows
            .Select(row => (Row: row, Key: key(row)))
            .Where(row => Prefix.ForAll(prefix => row.Key.StartsWith(prefix, comparison)) && After.ForAll(after => comparer.Compare(row.Key, after) > 0))
            .OrderBy(static row => row.Key, comparer)
            .Select(static row => row.Row);
    }

    public Seq<TRow> Over<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal)
        => toSeq(Limit.Fold(Ordered(rows, key, comparison), static (found, count) => found.Take(count))).Strict();

    public Fin<Page> Validated() => Fault.Unless(Limit.ForAll(static count => count >= 1), StorageReason.Invalid, this).Map(_ => this);

    internal static Operation<Seq<TRow>> Listed<TRow>(Option<Page> page, Func<StoreInterpreter, Page, Fin<IO<IO<Seq<TRow>>>>> hook)
        => page.IfNone(static () => new Page()).Validated().Reading(hook);
}

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default) {
    internal bool CanRetry(Replay replay, Error error)
        => replay switch {
            Replay.Once or Replay.Transactional => false,
            Replay.Atomic => StorageReason.All(error, static reason => reason == StorageReason.Contended) && RetryWhen.ForAll(retry => retry(error)),
            Replay.Pure or Replay.Idempotent => !StorageReason.IsCancelled(error) && RetryWhen.Match(
                Some: retry => !StorageReason.IsPermanentError(error) && retry(error),
                None: () => StorageReason.All(error, static reason => reason.IsTransient)),
        };
}

public abstract record StoreAddress {
    public IO<Store> Open(IO<Instant> now, Option<ExecutionPolicy> policy = default) => Connect(now).Map(interpreter => new Store(interpreter, policy, None));

    public IO<T> Use<T>(IO<Instant> now, Func<Store, IO<T>> body, Option<ExecutionPolicy> policy = default) => Open(now, policy).Using(body);

    protected internal abstract IO<StoreInterpreter> Connect(IO<Instant> now);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store : IAsyncDisposable {
    private readonly Option<ExecutionPolicy> _policy;
    private readonly Option<(Scope Scope, Atom<bool> Lease)> _ambient;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<(Scope Scope, Atom<bool> Lease)> ambient)
        => (Interpreter, _policy, _ambient) = (interpreter, policy, ambient);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Operation<T> op)
        => Try.lift(() => _ambient.ForAll(static held => held.Lease.Value)
            ? op.Prepare().Check(Interpreter, _ambient.Map(static held => held.Scope), _policy)
            : Errors.Closed).Run();

    internal static IO<T> Within<T>(StoreInterpreter target, Option<ExecutionPolicy> policy, Scope scope, Func<Store, IO<T>> work)
        => IO.lift(() => new Store(target, policy, Some((scope, Atom(value: true))))).Using(work);

    public IO<T> Run<T>(Operation<T> op) {
        return _policy.Bind(static held => held.Trace).Match(
            Some: source => IO.liftVAsync(env => source.HasListeners() ? ObservedAsync(source, env) : Planned(op).RunAsync(env)),
            None: () => Planned(op));

        async ValueTask<T> ObservedAsync(ActivitySource source, EnvIO env) {
            using Activity? activity = source.StartActivity($"{nameof(Store)}.{nameof(Run)}", ActivityKind.Client);
            Activity? observed = activity is { IsAllDataRequested: true } ? activity
                .SetTag("store.replay", op.Replay.ToString())
                .SetTag("store.scope", _ambient.Match(
                    Some: static held => held.Scope switch {
                        Scope.ReadTransaction => "read_transaction",
                        Scope.WriteTransaction => "write_transaction",
                        Scope.Batch => "batch",
                    },
                    None: static () => "none"))
                .SetTag("store.attempts", 0) : null;

            try {
                return await Planned(op, observed).RunAsync(env).ConfigureAwait(false);
            } catch (Exception thrown) {
                _ = observed is null ? unit : Completed(observed, Some(Error.New(thrown)));
                throw;
            }
        }
    }

    private IO<T> Planned<T>(Operation<T> op, Activity? activity = null) {
        IO<IO<IO<T>>> planned = IO.lift(() => _ambient.ForAll(static held => held.Lease.Value)
            ? op.Prepare().Bind(Interpreter, _ambient.Map(static held => held.Scope), _policy)
            : Errors.Closed);
        return (activity is null ? planned : planned.IfFail(error =>
                IO.lift(() => Completed(activity, Some(error))) >> IO.fail<IO<IO<T>>>(error)))
            .Bind(stage => Execute(stage.Flatten().BracketFail(), op.Replay, activity));
    }

    private IO<T> Execute<T>(IO<T> effect, Replay replay, Activity? activity) {
        Option<(ExecutionPolicy Policy, Schedule Schedule)> retry = _policy
            .Filter(_ => _ambient.IsNone && replay is Replay.Atomic or Replay.Pure or Replay.Idempotent)
            .Bind(policy => policy.Retry.Map(schedule => (policy, schedule)));
        return retry.Match(
            Some: held => IO.lift(() => held.Schedule.Run().GetEnumerator()).Using(delays =>
                Monad.recur(1, attempt => Started(effect, activity, attempt)
                    .Map(value => {
                        Recorded(activity, attempt, None, None);
                        return Next.Done<int, T>(value);
                    })
                    .IfFail(error => {
                        Option<TimeSpan> delay = held.Policy.CanRetry(replay, error) && delays.MoveNext()
                            ? Some(Delay(error, (TimeSpan)delays.Current))
                            : None;
                        Recorded(activity, attempt, Some(error), delay);
                        return delay.Match(
                            Some: wait => (wait > TimeSpan.Zero ? IO.yieldFor(wait) : unitIO).Map(_ => Next.Loop<int, T>(checked(attempt + 1))),
                            None: () => IO.fail<Next<int, T>>(error));
                    })).As(), static delays => IO.lift(delays.Dispose)),
            None: () => activity is null ? effect : Started(effect, activity, 1)
                .Map(value => {
                    Recorded(activity, 1, None, None);
                    return value;
                })
                .IfFail(error => IO.lift(() => Recorded(activity, 1, Some(error), None)) >> IO.fail<T>(error)));
    }

    private static TimeSpan Delay(Error error, TimeSpan scheduled) {
        TimeSpan server = StorageReason.RetryDelay(error).Match(Some: static delay => delay.ToTimeSpan(), None: static () => TimeSpan.Zero);
        return server >= scheduled ? server : scheduled;
    }

    private static IO<T> Started<T>(IO<T> effect, Activity? activity, int attempt)
        => activity is null ? effect : IO.lift(() => activity.SetTag("store.attempts", attempt)).Bind(_ => effect);

    private static Unit Recorded(Activity? activity, int attempt, Option<Error> error, Option<TimeSpan> delay) {
        _ = activity?.AddEvent(new ActivityEvent("store.attempt", tags: [
            new("attempt", attempt),
            new("outcome", Outcome(error)),
            new("retrying", delay.IsSome),
            .. error.Map(static cause => new KeyValuePair<string, object?>("error.reason", StorageReason.TelemetryReason(cause))).ToSeq(),
            .. delay.Map(static wait => new KeyValuePair<string, object?>("retry.delay_ms", wait.TotalMilliseconds)).ToSeq(),
        ]));
        return delay.IsNone && activity is not null ? Completed(activity, error) : unit;
    }

    private static Unit Completed(Activity? activity, Option<Error> error) {
        (string? reason, ActivityStatusCode status) = error.Match<(string?, ActivityStatusCode)>(
            Some: static cause => (StorageReason.TelemetryReason(cause), StorageReason.IsCancelled(cause) ? ActivityStatusCode.Unset : ActivityStatusCode.Error),
            None: static () => (null, ActivityStatusCode.Ok));
        return ignore(activity?.SetTag("store.outcome", Outcome(error)).SetTag("error.reason", reason).SetStatus(status, reason));
    }

    private static string Outcome(Option<Error> error)
        => error.Match(Some: static cause => StorageReason.IsCancelled(cause) ? "cancelled" : "error", None: static () => "ok");

    public ValueTask DisposeAsync()
        => _ambient.Match(
            Some: static held => {
                _ = held.Lease.Swap(static _ => false);
                return ValueTask.CompletedTask;
            },
            None: Interpreter.DisposeAsync);
}

public abstract class StoreInterpreter(IO<Instant> now) : IAsyncDisposable {

    // --- [LIFECYCLE]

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

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => IO.lift(() => plan(this)).Flatten().Flatten(),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Refused()),
        };

    protected internal virtual Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work) => Refused();

    protected internal virtual Fin<IO<IO<TResult>>> RunSavepoint<TResult>(Func<StoreInterpreter, IO<TResult>> work) => Refused();

    // --- [DOCUMENTS]

    protected internal virtual Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Stored<EncodedBytes>>>>> ListDocumentValues(string collection, Page page)
        => ListDocuments(collection, page).Then(listed => listed.FoldM(Seq<Stored<EncodedBytes>>(), (found, item) =>
            IO.lift(() => GetDocument(collection, item.Key)).Flatten().Flatten()
                .Map(next => next.Fold(found, static (items, document) => items.Add(document)))));

    // --- [VALUES]

    protected internal virtual Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page) => Refused();

    // --- [ROWS]

    protected internal virtual Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after, Option<int> limit,
        Option<Scope> scope) where TRow : class
        => after.IsNone && order.ForAll(static sort => sort.Nulls is NullOrder.Last)
            ? SelectRows(where, order.Map(static sort => (sort.Column, sort.Order)), limit, scope)
            : Refused();

    protected internal virtual Fin<IO<IO<long>>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<bool>>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope) => Refused();

    protected internal virtual Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope) => Refused();

    protected internal virtual Fin<IO<IO<long>>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Refused();

    protected internal virtual Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention) => Refused();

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

    protected internal virtual Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive) => maxActive.IsNone ? Lease(queue, worker, lease, count, partition) : Refused();

    protected internal virtual Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<LeaseTransition>>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => action is LeaseAction.Checkpoint { Extension.IsSome: true }
            ? Refused()
            : UpdateLease(queue, id, token, action).Map(static stage => stage.Map(static read => read.Map(static outcome => new LeaseTransition(outcome, None))));

    protected internal virtual Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where) => Refused();

    protected internal virtual Fin<IO<IO<Seq<WorkSummary>>>> InspectSummary(string queue, WorkFilter where)
        => Inspect(queue, where).Map(static stage => stage.Map(static read => read.Map(static items => items.Map(static item => new WorkSummary(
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
            item.Detail)).Strict())));

    // --- [BLOBS]

    protected internal virtual Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Refused();

    protected internal virtual Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read) => Refused();

    protected internal virtual Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page) => Refused();

    protected internal virtual Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Refused();

    // --- [STAGES]

    protected internal virtual StageBackend? Staging => null;

    protected internal virtual Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Staging?.Prepare(stageId, prefix, entries) ?? Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest) => Staging?.Seal(stageId, prefix, digest) ?? Refused();

    protected internal virtual Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when) => Staging?.Commit(stageId, prefix, when) ?? Refused();

    protected internal virtual Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Staging?.Discard(stageId, prefix) ?? Refused();

    protected internal virtual Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, Option<Guid> stage)
        => Staging?.Recover(prefix, staleAfter, when, Now, stage) ?? Refused();

    // --- [SEARCH]

    protected internal virtual Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> RebuildIndex<TRow>() where TRow : class => Refused();

    // --- [CACHE]

    protected internal virtual Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TKey, TValue>(string region, TKey key, bool allowStale) where TKey : notnull => Refused();

    protected internal virtual Fin<IO<IO<CacheLookup<TValue>>>> LookupCache<TValue>(string region, string key, StoreCodec<TValue> codec, bool allowStale) => Refused();

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => Refused();

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        where TKey : notnull => Refused();

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAddConditional<TKey, TValue>(string region, TKey key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, Option<CacheEntryPolicy> policy) where TKey : notnull => Refused();

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAddConditional<TValue>(string region, string key,
        Func<CacheFillContext<TValue>, IO<CacheFillResult<TValue>>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> SetCache<TKey, TValue>(string region, TKey key, TValue value, Option<CacheEntryPolicy> policy)
        where TKey : notnull => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> SetCache<TValue>(string region, string key, TValue value, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) where TKey : notnull => key is string text ? EvictKey(region, text) : Refused();

    protected internal virtual Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode)
        => mode is CacheRemoval.Evict ? EvictKey(region, key) : Refused();

    protected internal virtual Fin<IO<IO<Unit>>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode) where TKey : notnull
        => key is string text ? RemoveCacheKey(region, text, mode) : mode is CacheRemoval.Evict ? Evict(region, key) : Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.Count switch {
            0 => Fault.Unless(Capabilities.HasFlag(StoreCapabilities.Cache), StorageReason.Unsupported, (Engine: GetType(), Hook: nameof(EvictTags)))
                .Map(static _ => IO.pure(IO.pure(unit))),
            1 => EvictTag(region, tags[0]),
            _ => tags.Traverse(tag => EvictTag(region, tag)).As().Map(static stages =>
                stages.MapM(static stage => stage).Map(static reads => reads.IterM(static read => read))),
        };

    protected internal virtual Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull => Refused();

    // --- [NOTICES]

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => OpenWatch(channel, prefix).Map(static stage => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, WatchSubscription>(useAsync(stage.Flatten()))
            .Bind(static subscription => subscription.Notices.runSource)))));

    protected internal virtual Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix) => Refused();

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) => Refused();

    protected internal virtual Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Refused();
}
