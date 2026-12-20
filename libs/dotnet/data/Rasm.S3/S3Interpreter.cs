using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.S3.Objects;
using Rasm.S3.Publication;
using Rasm.S3.Transfers;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal static class WriteConditions {
    internal static Option<Precondition> Absent { get; } = Some<Precondition>(new Precondition.Absent());

    extension(Option<Precondition> when) {
        internal string? IfMatch => when.Bind(static held => held is Precondition.Matching { Revision: var revision } ? Some(revision.To()) : None).ValueUnsafe();

        internal string? IfNoneMatch => when.Exists(static held => held is Precondition.Absent) ? "*" : null;

        internal StorageReason Refusal => when.Map(static held => held is Precondition.Absent ? StorageReason.Taken : StorageReason.Conflict).IfNone(StorageReason.PreconditionFailed);

        internal Fin<Option<Precondition>> Stated
            => Fault
                .Unless(when.ForAll(static held => held is Precondition.Absent or Precondition.Matching), StorageReason.Unsupported, (Engine: typeof(S3Address), When: when))
                .Map(_ => when);
    }
}

internal sealed class S3Interpreter(IO<Instant> now, Bucket objects, S3StageBackend staging, Option<S3Interpreter.DeleteBatch> batch = default)
    : StoreInterpreter(now) {
    protected override StageBackend Staging { get; } = staging;

    internal sealed class DeleteBatch {
        private readonly Atom<HashMap<string, int>> _unconditional = Atom(HashMap<string, int>());
        private readonly Atom<Seq<(int Id, string Key, Revision Revision)>> _conditional = Atom(Seq<(int Id, string Key, Revision Revision)>());
        private int _nextId;

        internal Seq<string> UnconditionalKeys => toSeq(_unconditional.Value.Keys);

        internal Seq<(int Id, string Key, Revision Revision)> ConditionalItems => _conditional.Value;

        internal Atom<FrozenSet<string>> UnconditionalDeleted { get; } = Atom(FrozenSet<string>.Empty);

        internal Atom<HashMap<int, Option<Error>>> ConditionalOutcomes { get; } = Atom(HashMap<int, Option<Error>>());

        internal IO<IO<bool>> ScheduleUnconditional(string key)
            => _unconditional.SwapIO(held => held.AddOrUpdate(key, static count => count + 1, 1))
                .Map(held => held[key] is 1 ? IO.lift(() => UnconditionalDeleted.Value.Contains(key)) : IO.pure(value: false));

        internal IO<IO<bool>> ScheduleConditional(string key, Revision revision)
            => IO.lift(() => Interlocked.Increment(ref _nextId))
                .Bind(id => _conditional.SwapIO(held => held.Add((id, key, revision)))
                    .Map(_ => IO.lift(() => ConditionalOutcomes.Value.Find(id)
                        .ToFin(Fault.Of(StorageReason.Unreadable, key))
                        .Bind(static failure => failure.Match<Fin<bool>>(Some: static err => err, None: static () => true)))));
    }

    internal Bucket Objects { get; } = objects;

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Batch | StoreCapabilities.BatchMatching | StoreCapabilities.BatchStreams | StoreCapabilities.Blobs | StoreCapabilities.PresignBlob
            | (Objects.StageConditions.IsSucc ? StoreCapabilities.Stages : StoreCapabilities.None);

    public override async ValueTask DisposeAsync() {
        await (batch.IsNone ? staging.Close().Ensuring(IO.lift(Objects.Dispose)) : IO.pure(unit)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from pending in IO.lift(static () => new DeleteBatch())
           from read in IO.lift(() => plan(new S3Interpreter(Now, Objects, staging, Some(pending)))).Flatten()
           from unconditional in pending.UnconditionalKeys.IsEmpty
               ? IO.pure(unit)
               : from found in Objects.Bounded(pending.UnconditionalKeys, key => Objects.Tested(key, None).Map(revision => revision.Map(_ => key)))
                 let existing = found.Somes().Strict()
                 from removed in Objects.RemoveAll(existing)
                 let deleted = existing.ToFrozenSet(StringComparer.Ordinal)
                 from stored in pending.UnconditionalDeleted.SwapIO(_ => deleted)
                 select unit
           from conditional in ExecuteConditional(pending)
           from result in read
           select result;

    private IO<Unit> ExecuteConditional(DeleteBatch pending) {
        return DistinctRounds(pending.ConditionalItems)
            .FoldM(Seq<(int Id, Option<Error> Failure)>(), (prior, round) => Execute(round).Map(outcomes => prior + outcomes))
            .Bind(outcomes => pending.ConditionalOutcomes.SwapIO(_ => toHashMap(outcomes)))
            .Map(static _ => unit);

        IO<Seq<(int Id, Option<Error> Failure)>> Execute(Seq<(int Id, string Key, Revision Revision)> round)
            => Objects.Conditions.BatchDelete.IsSucc
                ? Objects.Bounded(toSeq(round.Chunk(Bucket.DeleteLimit)).Strict(), Objects.RemoveConditionalBatch).Map(chunks => chunks.Flatten())
                : Objects.Bounded(round, item => Objects.Delete(item.Key, Some<Precondition>(new Precondition.Matching(item.Revision)))
                    .Map(static _ => Option<Error>.None)
                    .IfFail(static error => IO.pure(Some(error)))
                    .Map(failure => (item.Id, Failure: failure)));
    }

    private static Seq<Seq<(int Id, string Key, Revision Revision)>> DistinctRounds(Seq<(int Id, string Key, Revision Revision)> items)
        => toSeq(items.AsEnumerable().Index()
            .GroupBy(static row => row.Item.Key, StringComparer.Ordinal)
            .SelectMany(static key => key.Select(static (row, round) => (row.Index, row.Item, Round: round)))
            .GroupBy(static row => row.Round)
            .OrderBy(static round => round.Key)
            .Select(static round => toSeq(round.OrderBy(static row => row.Index).Select(static row => row.Item)).Strict()));

    private static Fin<IO<IO<T>>> Plan<T>(Fin<IO<T>> plan) => plan.Map(static effect => effect.Map(IO.pure));

    // --- [BLOBS]

    protected override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key)
        => Plan(Objects.ValidKey(key).Map(valid => Objects.Head(valid).Map(static found => found.Map(static held => held.Blob))));

    protected override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Plan(Objects.ValidKey(key).Map(valid => Objects.Read(valid, read).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content)))));

    internal Fin<IO<IO<Option<T>>>> Read<T>(string key, Revision revision, BlobRead read, Func<BlobMeta, Stream, IO<T>> consume, Option<Scope> scope)
        => Plan((Objects.ValidKey(key),
                Fault.Unless(scope.IsNone || scope.Exists(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: typeof(S3Address), Scope: scope)),
                read.Validate(key),
                Objects.Conditions.PinnedRead)
            .Apply((valid, _, _, _) => read.Use(
                Objects.Read(valid, read, Some(revision)).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content))),
                consume))
            .As());

    protected override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Plan(S3Upload.Write(Objects, target, source, headers, when));

    protected override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => (Objects.ValidKey(key),
                when.Stated,
                when.IsNone ? unit : Objects.Conditions.Delete)
            .Apply((valid, condition, _) => batch.Match(
                Some: pending => condition.Match(
                    Some: held => held switch {
                        Precondition.Matching { Revision: var revision } => pending.ScheduleConditional(valid, revision),
                        Precondition.Absent or Precondition.Exists or Precondition.AtVersion => Objects.Delete(valid, condition).Map(IO.pure),
                    },
                    None: () => pending.ScheduleUnconditional(valid)),
                None: () => Objects.Delete(valid, condition).Map(IO.pure)))
            .As();

    protected override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page) => Objects.Listed(page).Map(IO.pure);

    internal Fin<IO<IO<long>>> Scan(Page page, Func<BlobMeta, IO<bool>> visit)
        => Plan(page.Validated().Map(valid => Objects.Scan(valid, visit)));

    protected override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Presign(key, method switch {
            PresignMethod.Get => HttpVerb.GET,
            PresignMethod.Put => HttpVerb.PUT,
        }, expiry);

    internal Fin<IO<IO<Uri>>> Presign(string key, HttpVerb verb, NodaTime.Duration expiry, Option<Action<GetPreSignedUrlRequest>> configure = default)
        => Plan((Objects.ValidKey(key), Fault.Unless(Enum.IsDefined(verb) && expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7),
                StorageReason.Invalid, (key, verb, expiry)))
            .Apply((valid, _) => Now.Bind(at => Objects.Sign(valid, verb, at + expiry, configure)))
            .As());
}
