using NodaTime;
using Rasm.Storage.Digests;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class StageBackend {
    protected enum StageGate {
        Acquire,
        Hold,
        Release,
    }

    protected closed record StageRecord {
        public sealed record Active(StageManifest Manifest, Option<IO<(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision)>> Publish = default) : StageRecord;

        public sealed record Discarded : StageRecord;
    }

    protected abstract StringComparer EntryComparer { get; }

    protected abstract Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries);

    protected abstract Fin<Unit> ValidateCondition(Option<Precondition> when);

    protected virtual Fin<Unit> ValidatePointer(StagePointer pointer, Seq<StageEntry> entries)
        => Fault.Unless(!entries.Exists(entry => EntryComparer.Equals(entry.StagedKey, pointer.Key) || EntryComparer.Equals(entry.DestinationKey, pointer.Key)),
            StorageReason.Invalid, pointer.Key);

    protected virtual IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) => body;

    protected virtual IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body)
        => Gate(stageId, prefix, StageGate.Release, body);

    protected abstract IO<Option<StageRecord>> Read(Guid stageId, string prefix);

    protected abstract IO<StageRecord> Write(StageManifest manifest);

    protected abstract IO<StageRecord> Decide(StageManifest decision);

    protected virtual IO<StageRecord> MarkDiscarded(Guid stageId, string prefix) => IO.pure<StageRecord>(new StageRecord.Discarded());

    protected abstract IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest);

    protected abstract IO<Unit> Cleanup(Guid stageId, string prefix);

    protected abstract IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff);

    internal Fin<Execution<StageManifest>> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries, Option<StagePointer> pointer)
        => from staged in Entries(stageId, prefix, pointer.Fold(entries, (rows, held) => rows.Map(entry => (entry.RelativeName, held.Destination(stageId, entry.DestinationKey)))))
           from allowed in pointer.Traverse(held => ValidatePointer(held, staged)).As()
           let expected = new StageManifest(stageId, prefix, staged, new StageState.Prepared()) { Pointer = pointer }
           select Execution.Direct(Gate(stageId, prefix, StageGate.Acquire,
               from existing in Read(stageId, prefix)
               from record in existing.Match(Some: IO.pure, None: () => Write(expected))
               from prepared in record is StageRecord.Active { Manifest: var found } && Matches(found, expected)
                   ? IO.pure(found)
                   : IO.fail<StageManifest>(Rejected(stageId, prefix, record))
               select prepared));

    internal Fin<Execution<Option<StageManifest>>> Lookup(Guid stageId, string prefix)
        => Validate(stageId, prefix, []).Map(_ => Execution.Direct(
            Read(stageId, prefix).Map(static record => record.Bind(static held => held is StageRecord.Active active ? Some(active.Manifest) : None))));

    internal Fin<Execution<StageManifest>> Seal(Guid stageId, string prefix, DigestKind digest)
        => Scoped(stageId, prefix, StageGate.Hold,
            from existing in Required(stageId, prefix)
            from record in existing is StageRecord.Active { Manifest: { State: StageState.Prepared } current }
                ? SealEntries(stageId, prefix, current.Entries, digest).Bind(receipts => Write(current with { State = new StageState.Sealed(receipts) }))
                : IO.pure(existing)
            from result in record is StageRecord.Active active && active.Manifest.State is not StageState.Prepared
                && Aligned(active.Manifest, active.Manifest.Receipts) && active.Manifest.Receipts.ForAll(receipt => receipt.Digest.Kind == digest)
                ? IO.pure(active.Manifest)
                : IO.fail<StageManifest>(Rejected(stageId, prefix, record))
            select result);

    internal Fin<Execution<StageManifest>> Commit(Guid stageId, string prefix, Option<Precondition> when)
        => ValidateCondition(when).Bind(_ => Scoped(stageId, prefix, StageGate.Release,
            Required(stageId, prefix).Bind(record => Finish(stageId, prefix, record, when, sweep: false)), static manifest => manifest));

    internal Fin<Execution<Unit>> Discard(Guid stageId, string prefix)
        => Scoped(stageId, prefix, StageGate.Release,
            Read(stageId, prefix).Bind(found => found.Traverse(record => Discarded(stageId, prefix, record)).As()).Map(static _ => unit));

    private IO<Unit> Discarded(Guid stageId, string prefix, StageRecord record)
        => record switch {
            StageRecord.Discarded => Cleanup(stageId, prefix),
            StageRecord.Active { Manifest.State: StageState.Committed or StageState.Published } => IO.fail<Unit>(Rejected(stageId, prefix, record)),
            StageRecord.Active => MarkDiscarded(stageId, prefix).Bind(decision => decision is StageRecord.Discarded
                ? Cleanup(stageId, prefix)
                : IO.fail<Unit>(Rejected(stageId, prefix, decision))),
        };

    internal Fin<Execution<Seq<StageManifest>>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, IO<Instant> now, Option<Guid> stage) {
        return (Fault.Unless(staleAfter >= NodaTime.Duration.Zero, StorageReason.Invalid, (Prefix: prefix, StaleAfter: staleAfter)),
                Validate(Guid.Empty, prefix, []),
                ValidateCondition(when))
            .Apply((_, _, _) => Execution.Direct(staleAfter == NodaTime.Duration.Zero
                ? Sweep(None)
                : now.Bind(at => staleAfter > at - Instant.MinValue ? IO.pure(Seq<StageManifest>()) : Sweep(Some(at - staleAfter)))))
            .As();

        IO<Seq<StageManifest>> Sweep(Option<Instant> cutoff)
            => stage.Map(static id => IO.pure(Seq(id))).IfNone(() => DiscoverStale(prefix, cutoff))
                .Bind(found => found.Map<K<IO, Option<StageManifest>>>(id => Recovered(id, prefix, cutoff, when, stage.IsNone)).PartitionFallible().As())
                .Bind(static outcome => {
                    Seq<StageManifest> recovered = outcome.Succs.Somes();
                    return outcome.Fails.IsEmpty ? IO.pure(recovered) : IO.fail<Seq<StageManifest>>(
                        StorageFailure.Interrupted(recovered.Map<object>(static manifest => manifest), Error.Many(outcome.Fails)));
                });
    }

    private IO<Option<StageManifest>> Recovered(Guid id, string prefix, Option<Instant> cutoff, Option<Precondition> when, bool sweep)
        => Recovering(id, prefix, cutoff,
            Read(id, prefix).Bind(found => found.Match(
                Some: record => record switch {
                    StageRecord.Active { Manifest.State: StageState.Prepared } or StageRecord.Discarded
                        => Discarded(id, prefix, record).Map(static _ => Option<StageManifest>.None),
                    StageRecord.Active { Manifest.State: StageState.Published } when sweep
                        => Cleanup(id, prefix).Map(static _ => Option<StageManifest>.None),
                    StageRecord.Active => Finish(id, prefix, record, when, sweep: true).Map(Some),
                },
                None: () => Cleanup(id, prefix).Map(static _ => Option<StageManifest>.None))));

    private IO<StageManifest> Finish(Guid id, string prefix, StageRecord record, Option<Precondition> when, bool sweep)
        => record switch {
            StageRecord.Active { Manifest: { State: StageState.Sealed { Receipts: var receipts } } sealedSet }
                => from aligned in IO.lift(Fault.Unless(Aligned(sealedSet, receipts), StorageReason.Corrupt, sealedSet))
                   let condition = sealedSet.Pointer.IsSome ? Some<Precondition>(new Precondition.Absent()) : when
                   let decision = sealedSet with { State = new StageState.Committed(receipts) { Condition = condition } }
                   from accepted in Decide(decision)
                   from published in accepted is StageRecord.Active { Manifest: var held } && Matches(held, decision)
                       ? Complete(id, prefix, accepted, condition, sweep: false)
                       : IO.fail<StageManifest>(Rejected(id, prefix, accepted))
                   select published,
            _ => Complete(id, prefix, record, when, sweep),
        };

    private IO<StageManifest> Complete(Guid id, string prefix, StageRecord record, Option<Precondition> when, bool sweep)
        => record switch {
            StageRecord.Active { Manifest: { State: StageState.Published published } terminal } when sweep || when.IsNone || published.Condition == when
                => Cleaned(terminal),
            StageRecord.Active { Manifest: { State: StageState.Committed decision } committed, Publish: var work }
                when (sweep || when.IsNone || decision.Condition == when) && Aligned(committed, decision.Receipts)
                => from publish in IO.lift(work.ToFin(Fault.Of(StorageReason.Corrupt, committed)))
                   from accepted in publish
                   from valid in IO.lift(Fault.Unless(Aligned(committed, accepted.Receipts) && committed.Pointer.IsSome == accepted.PointerRevision.IsSome,
                       StorageReason.Corrupt, committed))
                   let terminal = committed with { State = new StageState.Published(accepted.Receipts, accepted.PointerRevision) { Condition = decision.Condition } }
                   from written in FilePublication.AfterClaim(Write(terminal), terminal)
                   from completed in written is StageRecord.Active { Manifest: var held } && Matches(held, terminal)
                       ? Cleaned(held)
                       : IO.fail<StageManifest>(new StorageFailure(WriteDisposition.Committed, terminal, Rejected(id, prefix, written)))
                   select completed,
            _ => IO.fail<StageManifest>(Rejected(id, prefix, record)),
        };

    private IO<StageManifest> Cleaned(StageManifest terminal)
        => FilePublication.AfterClaim(Cleanup(terminal.StageId, terminal.StagePrefix), terminal).Map(_ => terminal);

    private IO<StageRecord> Required(Guid id, string prefix)
        => Read(id, prefix).Bind(found => IO.lift(found.Filter(static record => record is StageRecord.Active)
            .ToFin(Fault.Of(StorageReason.NotFound, (Stage: id, Prefix: prefix)))));

    private Fin<Execution<T>> Scoped<T>(Guid id, string prefix, StageGate mode, IO<T> body, Func<T, object>? receipt = null)
        => Validate(id, prefix, []).Map(_ => Execution.Direct(Gate(id, prefix, mode, body), receipt));

    protected Fin<Seq<StageEntry>> Entries(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => from nonEmpty in Fault.Unless(!entries.IsEmpty, StorageReason.Invalid, (Stage: stageId, Prefix: prefix))
           from unique in toSeq(entries.CountBy(static entry => entry.RelativeName, EntryComparer).Concat(entries.CountBy(static entry => entry.DestinationKey, EntryComparer)))
               .Traverse(static count => Fault.Unless(count.Value is 1, StorageReason.Invalid, (Entry: count.Key, Uses: count.Value))).As()
           from staged in Validate(stageId, prefix, entries)
           select staged;

    private static bool Matches(StageManifest actual, StageManifest expected)
        => actual.StageId == expected.StageId && string.Equals(actual.StagePrefix, expected.StagePrefix, StringComparison.Ordinal)
            && actual.Pointer == expected.Pointer && actual.Entries.AsEnumerable().SequenceEqual(expected.Entries)
            && actual.Receipts.AsEnumerable().SequenceEqual(expected.Receipts)
            && ((actual.State, expected.State) switch {
                (StageState.Prepared, StageState.Prepared) or (StageState.Sealed, StageState.Sealed) => true,
                (StageState.Committed left, StageState.Committed right) => left.Condition == right.Condition,
                (StageState.Published left, StageState.Published right) => left.Condition == right.Condition && left.PointerRevision == right.PointerRevision,
                _ => false,
            });

    private static bool Aligned(StageManifest manifest, Seq<FileReceipt> receipts)
        => !receipts.IsEmpty && receipts.Count == manifest.Entries.Count && manifest.Entries.Zip(receipts)
            .ForAll(static pair => pair.Second.ByteCount >= 0 && string.Equals(pair.First.DestinationKey, pair.Second.Key, StringComparison.Ordinal));

    private static Fault<StorageReason> Rejected(Guid stageId, string prefix, StageRecord record)
        => Fault.Of(StorageReason.PreconditionFailed, (Stage: stageId, Prefix: prefix, Record: record));
}
