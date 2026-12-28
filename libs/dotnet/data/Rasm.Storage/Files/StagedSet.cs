using System.ComponentModel;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

public sealed record StagePointer(string Key, Option<Precondition> Condition = default, Option<string> GenerationPrefix = default) {
    internal string Destination(Guid stageId, string key)
        => $"{GenerationPrefix.IfNone(() => Key + ".generations").TrimEnd('/')}/{stageId:N}/{key}";
}

public enum StagePhase {
    Prepared,
    Sealed,
    Committed,
    Published,
    Discarded,
}

public sealed record StageState([property: JsonPropertyName("state")] StagePhase Phase, Seq<FileReceipt> Receipts = default,
    Option<Precondition> Condition = default, Option<Revision> PointerRevision = default);

[Description("Files that become visible together. They are written to their staged keys, sealed by digest, and committed. From then on every reader finds them all, and a stop in between is made good by Recover")]
public sealed record StagedSet(Guid StageId, string StagePrefix, Seq<StageEntry> Entries, StageState State) {
    public static StoreCodec<StagedSet> Codec { get; } = StoreCodec.Json<StagedSet>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    public Option<StagePointer> Pointer { get; init; }

    [JsonIgnore]
    public Seq<FileReceipt> Receipts => State.Receipts;

    // --- [STEPS]

    public static Operation<StagedSet> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries, Option<StagePointer> pointer = default)
        => new StageRequest.Prepare(stageId, prefix, entries, pointer).Single;

    public Operation<StagedSet> Seal(DigestKind digest) => new StageRequest.Seal(StageId, StagePrefix, digest).Single;

    public Operation<StagedSet> Commit(Option<Precondition> when = default) => new StageRequest.Commit(StageId, StagePrefix, when).Single;

    public Operation<Unit> Discard() => new StageRequest.Discard(StageId, StagePrefix).Every.Map(static _ => unit);

    public static Operation<Option<StagedSet>> Lookup(Guid stageId, string prefix) => new StageRequest.Lookup(stageId, prefix).Every.Map(static found => found.Head);

    public Operation<Option<StagedSet>> Recover(Option<Precondition> when = default)
        => Recover(StagePrefix, NodaTime.Duration.Zero, when, Some(StageId)).Map(static sets => sets.Head);

    public static Operation<Seq<StagedSet>> Recover(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when = default, Option<Guid> stage = default)
        => new StageRequest.Recover(prefix, staleAfter, when, stage).Every;

    [Description("Finishes the set where a stop cut it off, and answers receipts of its files that hold what was written. Fewer than its entries means that some were never written, or have changed since")]
    public IO<Seq<FileReceipt>> Settled(Store store, Option<Precondition> when = default)
        => store.Run(Recover(when)).Bind(recovered => FileReceipt.Standing(store, recovered.IfNone(this).Receipts));

    // --- [PUBLICATION]

    [Description("Writes, seals and commits a set. The checkpoint gets it before the first file and again once it is sealed, for Recover after a stop")]
    public static IO<StagedSet> Publish(Store store, Guid stageId, string prefix, Seq<(string Key, BlobSource Source)> files, Option<DigestKind> digest = default,
        Option<Func<StagedSet, IO<Unit>>> checkpoint = default, Option<Precondition> condition = default, Option<StagePointer> pointer = default, Map<string, BlobHeaders> headers = default)
        => from sealedSet in store.Run(Prepare(stageId, prefix, files.Map(static file => (file.Key, file.Key)), pointer))
               .Using(
                   prepared =>
                       from noted in checkpoint.Fold(unitIO, (_, save) => save(prepared))
                       from written in files.Zip(prepared.Entries).IterM(row => store.Run(Written(row.Second, row.First.Source, headers.Find(row.First.Key))))
                       from sealedSet in store.Run(prepared.Seal(digest.IfNone(DigestKind.Xxh128)))
                       select sealedSet,
                   (prepared, result) => result.IsFail ? store.Run(prepared.Discard()) : unitIO)
           from decided in checkpoint.Fold(unitIO, (_, save) => save(sealedSet))
           from published in store.Run(sealedSet.Commit(condition))
           select published;

    private static Operation<Unit> Written(StageEntry entry, BlobSource source, Option<BlobHeaders> headers) {
        BlobHeaders content = headers.IfNone(static () => new BlobHeaders());
        return new Operation<Unit>(Replay.Once, (target, scope, _) => Scope.Writable(scope).Bind(_ => source.SingleFile).Bind(_ =>
            target.Staging is FolderStaging folder
                ? Execution.Direct(folder.Write(entry, source, content))
                : Blob.PlanWrite(target, scope, new BlobTarget.Named(entry.StagedKey), source, content, None)
                    .Map(static write => write.Map(static _ => unit))));
    }

    [Description("The set a pointer names, with the revision of the pointer")]
    public static Operation<Option<StagedSet>> Read(string pointerKey)
        => Blob.Read(pointerKey, static (meta, content) => Codec.Read(content).Bind(set => IO.lift(Fault
            .Unless(set.State.Phase is StagePhase.Published, StorageReason.Corrupt, meta.Key)
            .Map(_ => set with { State = set.State with { PointerRevision = Some(meta.Revision) } }))));
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record StageRequest {
    internal sealed record Prepare(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries, Option<StagePointer> Pointer) : StageRequest;

    internal sealed record Lookup(Guid StageId, string Prefix) : StageRequest;

    internal sealed record Seal(Guid StageId, string Prefix, DigestKind Digest) : StageRequest;

    internal sealed record Commit(Guid StageId, string Prefix, Option<Precondition> When) : StageRequest;

    internal sealed record Discard(Guid StageId, string Prefix) : StageRequest;

    internal sealed record Recover(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When, Option<Guid> Stage) : StageRequest;

    internal Operation<Seq<StagedSet>> Every
        => new(Replay.Idempotent, (target, scope, _) => (this is Lookup ? unit : Scope.Writable(scope)).Bind(_ => target.Stage(this)));

    internal Operation<StagedSet> Single => Every.MapFin(sets => sets.Head.ToFin(Fault.Of(StorageReason.Unreadable, this)));
}

public abstract class StageBackend {
    protected enum StageGate {
        Acquire,
        Hold,
        Release,
    }

    protected abstract StringComparer EntryComparer { get; }

    protected abstract Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries);

    protected abstract Fin<Unit> ValidateCondition(Option<Precondition> when);

    protected virtual Fin<Unit> ValidatePointer(StagePointer pointer, Seq<StageEntry> entries)
        => Fault.Unless(!entries.Exists(entry => EntryComparer.Equals(entry.StagedKey, pointer.Key) || EntryComparer.Equals(entry.DestinationKey, pointer.Key)),
            StorageReason.Invalid, pointer.Key);

    protected virtual IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) => body;

    protected virtual IO<Seq<StagedSet>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Seq<StagedSet>> body)
        => Gate(stageId, prefix, StageGate.Release, body);

    protected abstract IO<Option<StagedSet>> Read(Guid stageId, string prefix);

    protected abstract IO<StagedSet> Write(StagedSet set);

    protected abstract IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest);

    protected abstract IO<(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision)> Publish(StagedSet committed);

    protected abstract IO<Unit> Cleanup(Guid stageId, string prefix);

    protected abstract IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff);

    // --- [REQUESTS]

    internal Fin<Execution<Seq<StagedSet>>> Answer(StageRequest request, IO<Instant> now)
        => request switch {
            StageRequest.Prepare asked => Prepare(asked),
            StageRequest.Lookup { StageId: var id, Prefix: var prefix } => Validate(id, prefix, []).Map(_ => Execution.Direct(
                Read(id, prefix).Map(static found => found.Filter(static set => set.State.Phase is not StagePhase.Discarded).ToSeq()))),
            StageRequest.Seal { StageId: var id, Prefix: var prefix, Digest: var digest } => Scoped(id, prefix, StageGate.Hold,
                Required(id, prefix).Bind(set => Seal(set, digest))).Map(One),
            StageRequest.Commit { StageId: var id, Prefix: var prefix, When: var when } => ValidateCondition(when).Bind(_ => Scoped(id, prefix, StageGate.Release,
                Required(id, prefix).Bind(set => Finish(set, when, sweep: false)), static set => set)).Map(One),
            StageRequest.Discard { StageId: var id, Prefix: var prefix } => Scoped(id, prefix, StageGate.Release,
                Read(id, prefix).Bind(found => found.Traverse(Discard).As())).Map(static plan => plan.Map(static _ => Seq<StagedSet>())),
            StageRequest.Recover asked => Recover(asked, now),
        };

    private Fin<Execution<T>> Scoped<T>(Guid id, string prefix, StageGate mode, IO<T> body, Func<T, object>? receipt = null)
        => Validate(id, prefix, []).Map(_ => Execution.Direct(Gate(id, prefix, mode, body), receipt));

    private static Execution<Seq<StagedSet>> One(Execution<StagedSet> plan) => plan.Map(static set => Seq(set));

    private IO<StagedSet> Required(Guid id, string prefix)
        => Read(id, prefix).Bind(found => IO.lift(found.Filter(static set => set.State.Phase is not StagePhase.Discarded)
            .ToFin(Fault.Of(StorageReason.NotFound, (Stage: id, Prefix: prefix)))));

    private Fin<Execution<Seq<StagedSet>>> Prepare(StageRequest.Prepare asked)
        => from staged in Entries(asked.StageId, asked.Prefix,
               asked.Pointer.Fold(asked.Entries, (rows, held) => rows.Map(entry => (entry.RelativeName, held.Destination(asked.StageId, entry.DestinationKey)))))
           from allowed in asked.Pointer.Traverse(held => ValidatePointer(held, staged)).As()
           let expected = new StagedSet(asked.StageId, asked.Prefix, staged, new StageState(StagePhase.Prepared)) { Pointer = asked.Pointer }
           select One(Execution.Direct(Gate(asked.StageId, asked.Prefix, StageGate.Acquire,
               from existing in Read(asked.StageId, asked.Prefix)
               from set in existing.Match(Some: IO.pure, None: () => Write(expected))
               from prepared in set == expected ? IO.pure(set) : IO.fail<StagedSet>(Rejected(set))
               select prepared)));

    private IO<StagedSet> Seal(StagedSet existing, DigestKind digest)
        => from set in existing.State.Phase is StagePhase.Prepared
               ? SealEntries(existing.StageId, existing.StagePrefix, existing.Entries, digest).Bind(receipts => Write(existing with { State = new StageState(StagePhase.Sealed, receipts) }))
               : IO.pure(existing)
           from result in Aligned(set, set.Receipts) && set.Receipts.ForAll(receipt => receipt.Digest.Kind == digest) ? IO.pure(set) : IO.fail<StagedSet>(Rejected(set))
           select result;

    private IO<Unit> Discard(StagedSet set)
        => set.State.Phase switch {
            StagePhase.Discarded => Cleanup(set.StageId, set.StagePrefix),
            StagePhase.Prepared or StagePhase.Sealed => Write(set with { State = new StageState(StagePhase.Discarded) }).Bind(decision =>
                decision.State.Phase is StagePhase.Discarded ? Cleanup(set.StageId, set.StagePrefix) : IO.fail<Unit>(Rejected(decision))),
            StagePhase.Committed or StagePhase.Published => IO.fail<Unit>(Rejected(set)),
        };

    private Fin<Execution<Seq<StagedSet>>> Recover(StageRequest.Recover asked, IO<Instant> now) {
        return (Fault.Unless(asked.StaleAfter >= NodaTime.Duration.Zero, StorageReason.Invalid, asked), Validate(Guid.Empty, asked.Prefix, []), ValidateCondition(asked.When))
            .Apply((_, _, _) => Execution.Direct(asked.StaleAfter == NodaTime.Duration.Zero
                ? Sweep(None)
                : now.Bind(at => asked.StaleAfter > at - Instant.MinValue ? IO.pure(Seq<StagedSet>()) : Sweep(Some(at - asked.StaleAfter)))))
            .As();

        IO<Seq<StagedSet>> Sweep(Option<Instant> cutoff)
            => asked.Stage.Map(static id => IO.pure(Seq(id))).IfNone(() => DiscoverStale(asked.Prefix, cutoff))
                .Bind(found => found.Map<K<IO, Seq<StagedSet>>>(id => cutoff.IsNone && asked.Stage.IsSome
                    ? Gate(id, asked.Prefix, StageGate.Release, Recovered(id))
                    : Recovering(id, asked.Prefix, cutoff, Recovered(id))).PartitionFallible().As())
                .Bind(static outcome => {
                    Seq<StagedSet> recovered = outcome.Succs.Flatten().Strict();
                    return outcome.Fails.IsEmpty ? IO.pure(recovered) : IO.fail<Seq<StagedSet>>(
                        StorageFailure.Interrupted(recovered.Map<object>(static set => set), Error.Many(outcome.Fails)));
                });

        IO<Seq<StagedSet>> Recovered(Guid id)
            => Read(id, asked.Prefix).Bind(found => found.Match(
                Some: set => set.State.Phase switch {
                    StagePhase.Prepared or StagePhase.Discarded => Discard(set).Map(static _ => Seq<StagedSet>()),
                    StagePhase.Published when asked.Stage.IsNone => Cleanup(id, asked.Prefix).Map(static _ => Seq<StagedSet>()),
                    StagePhase.Sealed or StagePhase.Committed or StagePhase.Published => Finish(set, asked.When, sweep: true).Map(static done => Seq(done)),
                },
                None: () => Cleanup(id, asked.Prefix).Map(static _ => Seq<StagedSet>())));
    }

    private IO<StagedSet> Finish(StagedSet set, Option<Precondition> when, bool sweep)
        => set.State switch {
            { Phase: StagePhase.Sealed, Receipts: var receipts }
                => from aligned in IO.lift(Fault.Unless(Aligned(set, receipts), StorageReason.Corrupt, set))
                   let condition = set.Pointer.IsSome ? Some<Precondition>(new Precondition.Absent()) : when
                   let decision = set with { State = new StageState(StagePhase.Committed, receipts, condition) }
                   from accepted in Write(decision)
                   from published in accepted == decision ? Finish(accepted, condition, sweep: false) : IO.fail<StagedSet>(Rejected(accepted))
                   select published,
            { Phase: StagePhase.Published } held when sweep || when.IsNone || held.Condition == when => Cleaned(set),
            { Phase: StagePhase.Committed } held when (sweep || when.IsNone || held.Condition == when) && Aligned(set, held.Receipts)
                => from accepted in Publish(set)
                   from valid in IO.lift(Fault.Unless(Aligned(set, accepted.Receipts) && set.Pointer.IsSome == accepted.PointerRevision.IsSome, StorageReason.Corrupt, set))
                   let terminal = set with { State = new StageState(StagePhase.Published, accepted.Receipts, held.Condition, accepted.PointerRevision) }
                   from written in FilePublication.AfterClaim(Write(terminal), terminal)
                   from completed in written == terminal
                       ? Cleaned(written)
                       : IO.fail<StagedSet>(new StorageFailure(WriteDisposition.Committed, terminal, Rejected(written)))
                   select completed,
            _ => IO.fail<StagedSet>(Rejected(set)),
        };

    private IO<StagedSet> Cleaned(StagedSet terminal) => FilePublication.AfterClaim(Cleanup(terminal.StageId, terminal.StagePrefix), terminal).Map(_ => terminal);

    protected Fin<Seq<StageEntry>> Entries(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => from nonEmpty in Fault.Unless(!entries.IsEmpty, StorageReason.Invalid, (Stage: stageId, Prefix: prefix))
           from unique in toSeq(entries.CountBy(static entry => entry.RelativeName, EntryComparer).Concat(entries.CountBy(static entry => entry.DestinationKey, EntryComparer)))
               .Traverse(static count => Fault.Unless(count.Value is 1, StorageReason.Invalid, (Entry: count.Key, Uses: count.Value))).As()
           from staged in Validate(stageId, prefix, entries)
           select staged;

    private static bool Aligned(StagedSet set, Seq<FileReceipt> receipts)
        => !receipts.IsEmpty && receipts.Count == set.Entries.Count && set.Entries.Zip(receipts)
            .ForAll(static pair => pair.Second.ByteCount >= 0 && string.Equals(pair.First.DestinationKey, pair.Second.Key, StringComparison.Ordinal));

    private static Fault<StorageReason> Rejected(StagedSet set) => Fault.Of(StorageReason.PreconditionFailed, set);
}
