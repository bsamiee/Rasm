using Amazon.S3;
using Amazon.S3.Model;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class S3Interpreter(Bucket objects, S3StageBackend staging, Option<S3Interpreter.DeleteBatch> batch = default)
    : StoreInterpreter(objects.Now) {
    internal sealed class DeleteBatch(Bucket objects) {
        private sealed record Slot(string Key, Option<Precondition> When) {
            internal Atom<Fin<bool>> Result { get; } = Atom(Fin.Fail<bool>(Fault.Of(StorageReason.Unreadable, Key)));
        }

        private readonly Atom<(Seq<Slot> Pending, Seq<Slot> Taken)> _slots = Atom((Seq<Slot>(), Seq<Slot>()));

        internal IO<IO<bool>> Enqueue(string key, Option<Precondition> condition)
            => from slot in IO.lift(() => new Slot(key, condition))
               from staged in _slots.SwapIO(held => (held.Pending.Add(slot), []))
               select IO.lift(() => slot.Result.Value);

        internal IO<Unit> Flush(Option<string> key = default)
            => from batch in _slots.SwapIO(held => key.ForAll(name => held.Pending.Exists(slot => string.Equals(slot.Key, name, StringComparison.Ordinal)))
                   ? ([], held.Pending) : (held.Pending, []))
               from settled in batch.Taken.IndexBy(static slot => slot.Key, StringComparer.Ordinal)
                   .GroupBy(static row => row.index, static row => row.item, static (_, rows) => toSeq(rows).Strict())
                   .FoldM(HashMap<string, Error>(), Execute)
               from receipts in Bucket.Settled(batch.Taken.Filter(static slot => slot.Result.Value is not Fin<bool>.Succ(false))
                   .Map(static slot => slot.Result.Value.Map(_ => slot.Key)))
               select unit;

        private IO<HashMap<string, Error>> Execute(HashMap<string, Error> blocked, Seq<Slot> round)
            => from skipped in round.Choose(slot => blocked.Find(slot.Key).Map(cause => (Slot: slot, Cause: cause)))
                   .IterM(row => row.Slot.Result.SwapIO(_ => new StorageFailure(WriteDisposition.NotStarted, row.Slot.Key, row.Cause)).Map(static _ => unit))
               let ready = round.Filter(slot => !blocked.ContainsKey(slot.Key))
               from sent in ready.Chunk(Bucket.DeleteLimit).MapM(objects.Concurrency, items =>
                   objects.DeleteRound(toSeq(items.Select(static slot => (slot.Key, slot.When))).Strict())
                       .Bind(rows => items.Zip(rows).IterM(static row => row.First.Result.SwapIO(_ => row.Second).Map(static _ => unit))))
               select blocked.AddOrUpdateRange(ready.Choose(static slot => slot.Result.Value is Fin<bool>.Fail(var error) && !StorageFailure.CanReplay(error)
                   ? Some((slot.Key, error)) : None));
    }

    protected override StageBackend Staging => staging;
    internal Bucket Objects => objects;

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Batch | StoreCapabilities.BatchStreams | StoreCapabilities.Blobs | StoreCapabilities.PresignBlob
            | (objects.Has(S3Conditions.DeleteMatching) ? StoreCapabilities.BatchMatching : StoreCapabilities.None)
            | (objects.StageConditions.IsSucc ? StoreCapabilities.Stages : StoreCapabilities.None);

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => from pending in IO.lift(() => new DeleteBatch(objects))
           from prepared in IO.lift(() => plan(new S3Interpreter(objects, staging, Some(pending))))
           from read in prepared.Submit()
           from flushed in pending.Flush()
           from result in read
           select result;

    protected override Fin<Execution<Option<BlobMeta>>> HeadBlob(string key)
        => objects.ValidKey(key).Map(valid => Direct(objects.Head(valid).Map(static found => found.Map(static held => held.Blob)), Some(valid)));

    protected override Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default)
        => (objects.ValidKey(key), revision.IsNone ? unit : objects.Requires(S3Conditions.ReadMatching))
            .Apply((valid, _) => Direct(objects.Read(valid, read, revision).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content))), Some(valid)))
            .As();

    protected override Fin<Execution<WriteOutcome<FileReceipt>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => S3Upload.Write(objects, target, source, headers, when).Map(write => Direct(write, receipt: static result => result.Value));

    protected override Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when)
        => (objects.ValidKey(key), when.Stated, when.IsNone ? unit : objects.Requires(S3Conditions.DeleteMatching))
            .Apply((valid, condition, _) => batch.Match(
                Some: pending => Execution.Deferred(pending.Enqueue(valid, condition), deleted => (Key: valid, Deleted: deleted)),
                None: () => Execution.Direct(objects.Delete(valid, condition), deleted => (Key: valid, Deleted: deleted))))
            .As();

    protected override Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page)
        => objects.Listing(page).Map(valid => Direct(objects.Listed(valid, S3StageBackend.Public)));

    protected override Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => objects.Listing(page).Map(valid => Direct(objects.Scan(valid, continueAfter, S3StageBackend.Public)));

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

    private Execution<T> Direct<T>(IO<T> effect, Option<string> key = default, Func<T, object?>? receipt = null)
        => Execution.Direct(batch.Fold(effect, (work, pending) => pending.Flush(key).Bind(_ => work)), receipt);

    public override async ValueTask DisposeAsync() {
        await (batch.IsNone ? staging.Close().Ensuring(IO.lift(objects.Dispose)) : IO.pure(unit)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }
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
