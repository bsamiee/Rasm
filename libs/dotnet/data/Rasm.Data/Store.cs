using System.Collections.Generic;
using System.Data;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using LanguageExt.Traits;
using LinqToDB;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data;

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

    internal static Operation<Seq<TRow>> Listed<TRow>(Option<Page> page, Func<StoreInterpreter, Page, Fin<IO<IO<Seq<TRow>>>>> hook)
        => Fault
            .Unless(page.Bind(static held => held.Limit).ForAll(static limit => limit >= 1), DataReason.Invalid, page)
            .Reading((target, _) => hook(target, page.IfNone(static () => new Page())));
}

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default) {
    internal bool CanRetry<T>(Operation<T> operation, Error error)
        => !DataReason.IsCancelled(error)
            && !DataReason.IsPermanentError(error)
            && operation.Replay switch {
                Replay.Once or Replay.Transactional => false,
                Replay.Atomic => DataReason.Contended.IsCauseOf(error) && RetryWhen.ForAll(retry => retry(error)),
                Replay.Pure or Replay.Idempotent => RetryWhen.Match(
                    Some: retry => retry(error),
                    None: () => DataReason.Any(error, static reason => reason.IsTransient)),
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
    private readonly Option<Scope> _ambient;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<Scope> ambient) => (Interpreter, _policy, _ambient) = (interpreter, policy, ambient);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Operation<T> op) => op.Prepare().Check(Interpreter, _ambient, _policy);

    public IO<T> Run<T>(Operation<T> op) {
        return _policy.Bind(static held => held.Trace).Match(
            Some: source => IO.liftVAsync(env => source.HasListeners() ? ObservedAsync(source, env) : Planned(op, activity: null).RunAsync(env)),
            None: () => Planned(op, activity: null));

        async ValueTask<T> ObservedAsync(ActivitySource source, EnvIO env) {
            using Activity? activity = source.StartActivity($"{nameof(Store)}.{nameof(Run)}", ActivityKind.Client);
            if (activity is { IsAllDataRequested: true }) {
                _ = activity.SetTag("store.replay", op.Replay.ToString());
                _ = activity.SetTag("store.scope", _ambient.Match(
                    Some: static scope => scope switch {
                        Scope.ReadTransaction => "read_transaction",
                        Scope.WriteTransaction => "write_transaction",
                        Scope.Batch => "batch",
                    },
                    None: static () => "none"));
            }

            return await Planned(op, activity).RunAsync(env).ConfigureAwait(false);
        }
    }

    private IO<T> Planned<T>(Operation<T> op, Activity? activity)
        => IO.lift(() => op.Prepare().Bind(Interpreter, _ambient, _policy))
            .IfFail(error => {
                CompleteActivity(activity, attempts: 0, DataReason.IsCancelled(error) ? "cancelled" : "error", Some(DataReason.TelemetryReason(error)), error);
                return IO.fail<IO<IO<T>>>(error);
            })
            .Bind(stage => IO.lift(() => _policy.Bind(static held => held.Retry).Filter(_ => _ambient.IsNone)
                    .Match(
                        Some: static schedule => schedule.Run().GetIterator(),
                        None: static () => (Iterator<LanguageExt.Duration>)Iterator<LanguageExt.Duration>.Nil.Default))
                .Using(
                    initial => Monad.recur<IO, (int Attempt, Iterator<LanguageExt.Duration> Remaining), T>(
                        (1, initial),
                        state => stage.Flatten().BracketFail()
                            .Map(value => {
                                RecordAttempt(activity, state.Attempt, "ok", None, retrying: false, None);
                                CompleteActivity(activity, state.Attempt, "ok", None, None);
                                return Next.Done<(int Attempt, Iterator<LanguageExt.Duration> Remaining), T>(value);
                            })
                            .IfFail(error => {
                                string reason = DataReason.TelemetryReason(error);
                                string outcome = DataReason.IsCancelled(error) ? "cancelled" : "error";
                                bool retry = _policy.Exists(held => held.CanRetry(op, error)) && !state.Remaining.IsEmpty;
                                if (!retry) {
                                    RecordAttempt(activity, state.Attempt, outcome, Some(reason), retrying: false, None);
                                    CompleteActivity(activity, state.Attempt, outcome, Some(reason), Some(error));
                                    return IO.fail<Next<(int Attempt, Iterator<LanguageExt.Duration> Remaining), T>>(error);
                                }

                                TimeSpan scheduled = (TimeSpan)state.Remaining.Head;
                                TimeSpan delay = DataReason.RetryDelay(error)
                                    .Map(static server => server.ToTimeSpan())
                                    .Match(Some: server => server > scheduled ? server : scheduled, None: () => scheduled);
                                TimeSpan wait = delay > TimeSpan.Zero ? delay : TimeSpan.Zero;
                                RecordAttempt(activity, state.Attempt, outcome, Some(reason), retrying: true, Some(wait));
                                Iterator<LanguageExt.Duration> next = state.Remaining.Tail;
                                return (wait > TimeSpan.Zero ? IO.yieldFor(wait) : unitIO)
                                    .Map(_ => Next.Loop<(int Attempt, Iterator<LanguageExt.Duration> Remaining), T>((state.Attempt + 1, next)));
                            }))
                        .As(),
                    static iterator => IO.lift(iterator.Dispose)));

    private static void RecordAttempt(Activity? activity, int attempt, string outcome, Option<string> reason, bool retrying, Option<TimeSpan> delay) {
        if (activity is not { IsAllDataRequested: true })
            return;

        ActivityTagsCollection tags = new() {
            { "attempt", attempt },
            { "outcome", outcome },
            { "retrying", retrying },
        };
        reason.Iter(text => tags.Add("error.reason", text));
        delay.Iter(wait => tags.Add("retry.delay_ms", wait.TotalMilliseconds));
        _ = activity.AddEvent(new ActivityEvent("store.attempt", tags: tags));
    }

    private static void CompleteActivity(Activity? activity, int attempts, string outcome, Option<string> reason, Option<Error> error) {
        if (activity is not { IsAllDataRequested: true })
            return;

        _ = activity.SetTag("store.attempts", attempts);
        _ = activity.SetTag("store.outcome", outcome);
        reason.Iter(text => _ = activity.SetTag("error.reason", text));
        if (error.IsNone)
            _ = activity.SetStatus(ActivityStatusCode.Ok);
        else if (!error.Exists(DataReason.IsCancelled))
            _ = activity.SetStatus(ActivityStatusCode.Error, reason.IfNone("error"));
    }

    public ValueTask DisposeAsync() => _ambient.IsNone ? Interpreter.DisposeAsync() : ValueTask.CompletedTask;
}

public abstract class StoreInterpreter(IO<Instant> now) : IAsyncDisposable {

    // --- [LIFECYCLE]

    protected IO<Instant> Now { get; } = now;

    protected internal virtual StoreCapabilities Capabilities => StoreCapabilities.None;

    public virtual ValueTask DisposeAsync() {
        GC.SuppressFinalize(this);
        return ValueTask.CompletedTask;
    }

    private Fault<DataReason> Refused([CallerMemberName] string hook = "") => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Hook: hook));

    // --- [SCOPES]

    protected internal virtual Fin<Unit> Accepts(Scope scope)
        => Fault.Unless(
            scope switch {
                Scope.ReadTransaction => Capabilities.HasFlag(StoreCapabilities.ReadTransaction),
                Scope.WriteTransaction => Capabilities.HasFlag(StoreCapabilities.WriteTransaction),
                Scope.Batch => Capabilities.HasFlag(StoreCapabilities.Batch),
            },
            DataReason.Unsupported,
            (Engine: GetType(), Scope: scope));

    protected internal virtual IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan) => IO.lift(() => plan(this)).Flatten().Flatten();

    protected internal virtual Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work) => Refused();

    // --- [DOCUMENTS]

    protected internal virtual Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page) => Refused();

    protected internal virtual Fin<IO<IO<Seq<Stored<EncodedBytes>>>>> ListDocumentValues(string collection, Page page)
        => ListDocuments(collection, page).Map(stage => stage.Map(read => read.Bind(listed => listed
            .Traverse(item => IO.lift(GetDocument(collection, item.Key)).Flatten().Flatten())
            .As()
            .Map(static found => found.Somes().Strict()))));

    // --- [VALUES]

    protected internal virtual Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key) => Refused();

    protected internal virtual Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Refused();

    protected internal virtual Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page) => Refused();

    // --- [ROWS]

    protected internal virtual Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) where TRow : class => Refused();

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

    protected internal virtual Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Refused();

    protected internal virtual Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where) => Refused();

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

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec,
        Option<CacheEntryPolicy> policy) => Refused();

    protected internal virtual Fin<IO<IO<TValue>>> GetOrAdd<TKey, TValue>(string region, TKey key, Func<IO<TValue>> factory, Option<CacheEntryPolicy> policy)
        where TKey : notnull => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> Evict<TKey>(string region, TKey key) where TKey : notnull => key is string text ? EvictKey(region, text) : Refused();

    protected internal virtual Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Refused();

    protected internal virtual Fin<IO<IO<Unit>>> Retain<TKey>(string region, Func<TKey, bool> keep) where TKey : notnull => Refused();

    // --- [NOTICES]

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => Refused();

    protected internal virtual Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => Watch(channel, prefix).Map(stage => stage.Map(read => read.Bind(source => WatchSubscription.FromSource(channel, prefix, source, Now))));

    protected internal virtual Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) => Refused();

    protected internal virtual Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Refused();
}
