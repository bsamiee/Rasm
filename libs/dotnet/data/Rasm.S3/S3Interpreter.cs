using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.S3.Objects;
using Rasm.S3.Publication;
using Rasm.S3.Transfers;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class S3Interpreter(IO<Instant> now, Bucket objects, S3StageBackend staging, Option<S3Interpreter.DeleteBatch> batch = default)
    : StoreInterpreter(now) {
    internal sealed class DeleteBatch(Bucket objects) {
        private sealed record Slot(string Key, Option<Precondition> When) {
            internal Atom<Option<Fin<bool>>> Result { get; } = Atom(Option<Fin<bool>>.None);
        }

        private readonly Atom<Seq<Slot>> _slots = Atom(Seq<Slot>());

        internal IO<IO<bool>> Enqueue(string key, Option<Precondition> condition)
            => from slot in IO.lift(() => new Slot(key, condition))
               from staged in _slots.SwapIO(held => held.Add(slot))
               select IO.lift(() => slot.Result.Value.ToFin(Fault.Of(StorageReason.Unreadable, key)).Bind(identity));

        internal IO<Unit> Flush(Option<string> key = default)
            => IO.lift(() => _slots.Value).Bind(slots => slots.IsEmpty || !key.ForAll(name => slots.Exists(slot => string.Equals(slot.Key, name, StringComparison.Ordinal)))
                ? IO.pure(unit)
                : from cleared in _slots.SwapIO(static _ => Seq<Slot>())
                  from settled in Rounds(slots).FoldM(HashMap<string, Error>(), Execute)
                  let failures = slots.Choose(static slot => slot.Result.Value.Bind(static result => result.Match(_ => Option<Error>.None, Some))).Strict()
                  let receipts = slots.Choose(static slot => slot.Result.Value.Bind(result => result.Match(
                      deleted => deleted ? Some(slot.Key) : None, static _ => Option<string>.None))).Strict()
                  from result in failures.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(receipts.IsEmpty
                      ? Error.Many(failures)
                      : new StorageFailure(WriteDisposition.Partial, receipts, Error.Many(failures)))
                  select result);

        private IO<HashMap<string, Error>> Execute(HashMap<string, Error> blocked, Seq<Slot> round)
            => from skipped in round.Choose(slot => blocked.Find(slot.Key).Map(cause => (Slot: slot, Cause: cause)))
                   .IterM(row => row.Slot.Result.SwapIO(_ => Some(Fin.Fail<bool>(new StorageFailure(WriteDisposition.NotStarted, row.Slot.Key, row.Cause))))
                       .Map(static _ => unit))
               let ready = round.Filter(slot => !blocked.ContainsKey(slot.Key))
               from sent in objects.Bounded(toSeq(ready.Chunk(Bucket.DeleteLimit)).Strict(), items =>
                   objects.DeleteRound(toSeq(items.Select(static slot => (slot.Key, slot.When))).Strict())
                       .Bind(rows => toSeq(items.Zip(rows)).IterM(static row => row.First.Result.SwapIO(_ => Some(row.Second)).Map(static _ => unit))))
               select blocked.AddOrUpdateRange(ready.Choose(static slot => slot.Result.Value.Bind(result => result.Match(
                   _ => Option<(string, Error)>.None, error => StorageFailure.CanReplay(error) ? None : Some((slot.Key, error))))));

        private static Seq<Seq<Slot>> Rounds(Seq<Slot> slots)
            => toSeq(slots.AsEnumerable().Index()
                .GroupBy(static row => row.Item.Key, StringComparer.Ordinal)
                .SelectMany(static key => key.Select(static (row, round) => (row.Index, row.Item, Round: round)))
                .GroupBy(static row => row.Round)
                .OrderBy(static round => round.Key)
                .Select(static round => toSeq(round.OrderBy(static row => row.Index).Select(static row => row.Item)).Strict()));
    }

    protected override StageBackend Staging => staging;

    internal Bucket Objects => objects;

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Batch | StoreCapabilities.BatchStreams | StoreCapabilities.Blobs | StoreCapabilities.PresignBlob
            | (objects.Has(S3Conditions.DeleteMatching) ? StoreCapabilities.BatchMatching : StoreCapabilities.None)
            | (objects.StageConditions.IsSucc ? StoreCapabilities.Stages : StoreCapabilities.None);

    public override async ValueTask DisposeAsync() {
        await (batch.IsNone ? staging.Close().Ensuring(IO.lift(objects.Dispose)) : IO.pure(unit)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => from pending in IO.lift(() => new DeleteBatch(objects))
           from prepared in IO.lift(() => plan(new S3Interpreter(Now, objects, staging, Some(pending))))
           from read in prepared.Submit()
           from flushed in pending.Flush()
           from result in read
           select result;

    private Execution<T> Read<T>(IO<T> effect, Option<string> key = default)
        => Execution.Direct(batch.Fold(effect, (work, pending) => pending.Flush(key).Bind(_ => work)));

    protected override Fin<Execution<Option<BlobMeta>>> HeadBlob(string key)
        => objects.ValidKey(key).Map(valid => Read(objects.Head(valid).Map(static found => found.Map(static held => held.Blob)), Some(valid)));

    protected override Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default)
        => (objects.ValidKey(key), revision.IsNone ? unit : objects.Requires(S3Conditions.ReadMatching))
            .Apply((valid, _) => Read(objects.Read(valid, read, revision).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content))), Some(valid)))
            .As();

    protected override Fin<Execution<WriteOutcome<FileReceipt>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => S3Upload.Write(objects, target, source, headers, when).Map(write => Execution.Direct(
            batch.Fold(write, static (work, pending) => pending.Flush().Bind(_ => work)), static result => result.Value));

    protected override Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when)
        => (objects.ValidKey(key), when.Stated, when.IsNone ? unit : objects.Requires(S3Conditions.DeleteMatching))
            .Apply((valid, condition, _) => batch.Match(
                Some: pending => Execution.Deferred(pending.Enqueue(valid, condition), deleted => (Key: valid, Deleted: deleted)),
                None: () => Execution.Direct(objects.Delete(valid, condition), deleted => (Key: valid, Deleted: deleted))))
            .As();

    protected override Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page)
        => objects.Listing(page).Map(valid => Read(objects.Listed(valid, S3StageBackend.Public)));

    protected override Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => objects.Listing(page).Map(valid => Read(objects.Scan(valid, continueAfter, S3StageBackend.Public)));

    protected override Fin<Execution<Uri>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Presign(key, method switch {
            PresignMethod.Get => HttpVerb.GET,
            PresignMethod.Put => HttpVerb.PUT,
        }, expiry);

    internal Fin<Execution<Uri>> Presign(string key, HttpVerb verb, NodaTime.Duration expiry, Option<Action<GetPreSignedUrlRequest>> configure = default)
        => (objects.ValidKey(key), Fault.Unless(Enum.IsDefined(verb) && expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7),
                StorageReason.Invalid, (key, verb, expiry)))
            .Apply((valid, _) => Execution.Direct(Now.Bind(at => objects.Sign(valid, verb, at + expiry, configure))))
            .As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WriteConditions {
    internal static Option<Precondition> Absent { get; } = Some<Precondition>(new Precondition.Absent());

    extension(Option<Precondition> when) {
        internal string? IfMatch => when.Bind(static held => held is Precondition.Matching { Revision: var revision } ? Some(revision.To()) : None).ValueUnsafe();

        internal string? IfNoneMatch => when.Exists(static held => held is Precondition.Absent) ? "*" : null;

        internal StorageReason Refusal => when.Map(static held => held is Precondition.Absent ? StorageReason.Taken : StorageReason.Conflict).IfNone(StorageReason.PreconditionFailed);

        internal Fin<Option<Precondition>> Stated
            => Fault.Unless(when.ForAll(static held => held is Precondition.Absent or Precondition.Matching), StorageReason.Unsupported,
                (Engine: typeof(S3Address), When: when)).Map(_ => when);
    }
}
