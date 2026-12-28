using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Net.Mime;
using System.Text.Json.Serialization.Metadata;
using Amazon.S3.Model;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class StageLease : IDisposable {
    private const string Expiration = "lease-expires";

    private readonly Bucket _owner;
    private readonly IO<Instant> _now;
    private readonly CancellationTokenSource _stop = new();
    private readonly CancellationToken _lifetime;
    private Option<ForkIO<Unit>> _renewing;
    private readonly Atom<(Revision Revision, Instant Expires)> _held;
    private int _busy;

    internal StageLease(Bucket owner, IO<Instant> now, string key, Revision revision, Instant expires)
        => (_owner, _now, Key, _held, _lifetime) = (owner, now, key, Atom((Revision: revision, Expires: expires)), _stop.Token);

    internal string Key { get; }

    internal IO<bool> IsActive => _lifetime.IsCancellationRequested ? IO.pure(value: false) : _now.Map(at => at < _held.Value.Expires);

    internal static Fin<(Revision Revision, Instant Expires)> Read(string key, GetObjectMetadataResponse response)
        => (ObjectMetadata.Tag(key, response.ETag),
                Optional(response.Metadata[Expiration])
                    .Bind(text => InstantPattern.ExtendedIso.Parse(text) is { Success: true } parsed ? Some(parsed.Value) : None)
                    .ToFin(Fault.Of(StorageReason.Corrupt, key)))
            .Apply(static (revision, expires) => (revision, expires))
            .As();

    internal static IO<Revision> Put(Bucket owner, string key, Precondition condition, Instant expires)
        => IO.lift(Guid.NewGuid)
            .Bind(id => new S3Upload(
                owner,
                key,
                UploadBody.Of(id.ToByteArray()),
                new BlobHeaders(Metadata: Map((Expiration, InstantPattern.ExtendedIso.Format(expires)))),
                HashMap<DigestKind, ContentDigest>(),
                Some(condition), Some(id.ToString("N"))).Whole());

    internal IO<Unit> Start()
        => use(() => new PeriodicTimer(_owner.LeaseDuration / 3))
            .Bind(timer => IO.liftVAsync(() => TickAsync(timer))
                .Bind(tick => tick ? _held.ValueIO.Bind(Renew).Map(static _ => true) : IO.pure(value: false))
                .RepeatWhile(identity)
                .Map(static _ => unit))
            .Bracket()
            .IfFail(_ => IO.liftAsync(() => _stop.CancelAsync().ToUnit()))
            .Fork()
            .Bind(fork => IO.lift(() => _renewing = Some(fork)).Map(static _ => unit));

    private async ValueTask<bool> TickAsync(PeriodicTimer timer) {
        try {
            return await timer.WaitForNextTickAsync(_lifetime).ConfigureAwait(false);
        } catch (OperationCanceledException) when (_lifetime.IsCancellationRequested) {
            return false;
        }
    }

    private IO<Unit> Renew((Revision Revision, Instant Expires) held)
        => from at in _now
           let remaining = (held.Expires - at).ToTimeSpan()
           from active in IO.lift(Fault.Unless(remaining > TimeSpan.Zero, StorageReason.Contended, Key))
           let expires = at + NodaTime.Duration.FromTimeSpan(_owner.LeaseDuration)
           from revision in Put(_owner, Key, new Precondition.Matching(held.Revision), expires).Timeout(remaining)
           from updated in _held.SwapIO(_ => (revision, expires))
           select unit;

    internal IO<T> Run<T>(IO<T> body, IO<Unit>? completed = null)
        => IO.liftVAsync(env => Interlocked.CompareExchange(ref _busy, 1, 0) is 0
            ? RunAsync(body, completed ?? IO.pure(unit), env)
            : IO.fail<T>(Fault.Of(StorageReason.Contended, Key)).RunAsync(env));

    private async ValueTask<T> RunAsync<T>(IO<T> body, IO<Unit> completed, EnvIO env) {
        try {
            using EnvIO settled = EnvIO.New(env.Resources, CancellationToken.None, env.Source, env.SyncContext);
            return await IO.liftVAsync(OwnedAsync).Ensuring(completed).RunAsync(settled).ConfigureAwait(false);
        } finally {
            Volatile.Write(ref _busy, 0);
        }

        async ValueTask<T> OwnedAsync() {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _lifetime);
            using EnvIO active = EnvIO.New(env.Resources, linked.Token, env.Source, env.SyncContext);
            try {
                return await IsActive.Bind(held => held ? body : IO.fail<T>(Fault.Of(StorageReason.Contended, Key)))
                    .RunAsync(active).ConfigureAwait(false);
            } catch (OperationCanceledException) when (_lifetime.IsCancellationRequested && !env.Token.IsCancellationRequested) {
                throw Fault.Of(StorageReason.Contended, Key).ToErrorException();
            }
        }
    }

    internal IO<Unit> Release()
        => (from stopped in IO.liftAsync(() => _stop.CancelAsync().ToUnit())
            from renewed in _renewing.Traverse(static fork => fork.Await).As()
            from deleted in _owner.Remove(Key, Some<Precondition>(new Precondition.Matching(_held.Value.Revision)))
                | @catch(StorageReason.Conflict.IsCauseOf, static _ => IO.pure(value: false))
            select unit).Ensuring(IO.lift(Dispose));

    public void Dispose() => _stop.Dispose();
}

internal sealed class S3StageBackend(Bucket owner, IO<Instant> now) : StageBackend {
    private sealed record Claim(Precondition When, Option<string> SourceVersion = default);

    private sealed record StageDecision(Option<StagedSet> Committed, Seq<Claim> Claims = default, Option<Precondition> Pointer = default);

    private const string PreparedSuffix = ".prepared.json";
    private const string SealedSuffix = ".sealed.json";
    private const string DecisionSuffix = ".decision.json";
    private const string CompletionSuffix = ".completion.json";
    private const string LeaseSuffix = ".lease";

    private static readonly StoreCodec<StageDecision> s_decision = StoreCodec.Json<StageDecision>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
    private readonly ConcurrentDictionary<string, StageLease> _leases = new(StringComparer.Ordinal);

    protected override StringComparer EntryComparer => StringComparer.Ordinal;

    // --- [LEASES]

    internal IO<Unit> Close()
        => IO.lift(() => toSeq(_leases.Values).Strict())
            .Bind(leases => leases.Map<K<IO, Unit>>(Released).PartitionFallible().As())
            .Bind(static outcome => outcome.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(outcome.Fails)));

    protected override IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) {
        string key = Folder(prefix, stageId) + LeaseSuffix;
        return Tracked(key).Bind(existing => existing.Match(
            Some: lease => lease.Run(body, mode is StageGate.Release ? Released(lease) : null),
            None: () => Acquire(key).Using(lease => lease.Run(body),
                (lease, result) => when(mode is StageGate.Release || result.IsFail, Released(lease)))));
    }

    protected override IO<Seq<StagedSet>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Seq<StagedSet>> body) {
        string folder = Folder(prefix, stageId);
        string key = folder + LeaseSuffix;
        return Tracked(key).Bind(local => local.IsSome
            ? IO.pure(Option<StageLease>.None)
            : Acquire(key).Map(Some) | @catch(StorageReason.Contended.IsCauseOf, static _ => IO.pure(Option<StageLease>.None)))
            .Using(
                acquired => acquired.Match(
                    Some: lease => lease.Run(cutoff.Fold(body,
                        (recover, limit) => owner.Walk(new Page(Prefix: folder), initial: true, (_, meta) => {
                            bool stale = meta.UpdatedAt <= limit || !(meta.Key.StartsWith(folder + '/', StringComparison.Ordinal) || IsMarker(folder, meta.Key));
                            return IO.pure(stale ? Next.Loop<bool, bool>(stale) : Next.Done<bool, bool>(stale));
                        })
                            .Bind(stale => stale ? recover : IO.pure(Seq<StagedSet>())))),
                    None: static () => IO.pure(Seq<StagedSet>())),
                acquired => acquired.Traverse(Released).As().Map(static _ => unit));
    }

    private IO<Option<StageLease>> Tracked(string key)
        => IO.lift(() => _leases.TryGetValue(key, out StageLease? lease) ? Some(lease) : Option<StageLease>.None)
            .Bind(found => found.Traverse(lease => lease.IsActive.Bind(active => active
                ? IO.pure(Some(lease)) : Released(lease).Map(static _ => Option<StageLease>.None))).As().Map(static held => held.Flatten()));

    private IO<StageLease> Acquire(string key)
        => (from held in owner.Head(key, response => StageLease.Read(key, response))
            from at in now
            from condition in IO.lift(held.Match(
                Some: row => Fault.Unless(row.Expires <= at, StorageReason.Contended, (Key: key, row.Expires))
                    .Map<Precondition>(_ => new Precondition.Matching(row.Revision)),
                None: static () => new Precondition.Absent()))
            let expires = at + NodaTime.Duration.FromTimeSpan(owner.LeaseDuration)
            from revision in StageLease.Put(owner, key, condition, expires)
                .MapFail(error => StorageReason.Taken.IsCauseOf(error) || StorageReason.Conflict.IsCauseOf(error)
                    ? Fault.Of(StorageReason.Contended, key, inner: error) : error)
            from lease in IO.lift(() => new StageLease(owner, now, key, revision, expires))
            from started in lease.Start()
            from tracked in IO.lift(() => _leases.TryAdd(key, lease))
            from registered in tracked ? IO.pure(unit) : lease.Release().Bind(_ => IO.fail<Unit>(Fault.Of(StorageReason.Contended, key)))
            select lease).Uninterrupted;

    private IO<Unit> Released(StageLease lease)
        => IO.lift(() => _leases.TryRemove(new KeyValuePair<string, StageLease>(lease.Key, lease)))
            .Bind(removed => removed ? lease.Release() : IO.pure(unit)).Uninterrupted;

    // --- [MANIFESTS]

    protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries) {
        string folder = Folder(prefix, stageId);
        return from supported in owner.StageConditions
               from root in owner.ValidKey(prefix.TrimEnd('/'))
               from marker in stageId == Guid.Empty && entries.IsEmpty ? root : owner.ValidKey(folder + CompletionSuffix)
               from staged in entries.Traverse(entry => (
                   owner.ValidKey(folder + '/' + entry.RelativeName),
                   owner.ValidKey(entry.DestinationKey),
                   Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName) && !Reserved(folder, entry.DestinationKey), StorageReason.Invalid, entry))
                   .Apply((source, destination, _) => new StageEntry(entry.RelativeName, source, destination)).As()).As()
               select staged;
    }

    protected override Fin<Unit> ValidateCondition(Option<Precondition> when)
        => Fault.Unless(when.ForAll(static held => held is Precondition.Absent), StorageReason.Unsupported, when);

    protected override Fin<Unit> ValidatePointer(StagePointer pointer, Seq<StageEntry> entries)
        => (base.ValidatePointer(pointer, entries),
                owner.ValidKey(pointer.Key),
                pointer.Condition.Stated,
                Fault.Unless(entries.ForAll(entry => !Reserved(entry.StagedKey[..^(entry.RelativeName.Length + 1)], pointer.Key)), StorageReason.Invalid, pointer.Key))
            .Apply(static (_, _, _, _) => unit).As();

    protected override IO<Option<StagedSet>> Read(Guid stageId, string prefix) {
        string folder = Folder(prefix, stageId);
        return Marker(CompletionSuffix, StagePhase.Published).Bind(terminal => terminal.IsSome
            ? IO.pure(terminal)
            : ReadJson(folder + DecisionSuffix, s_decision).Bind(recorded => recorded.Match(
                Some: journal => journal.Committed.Match(
                    Some: set => Valid(DecisionSuffix, StagePhase.Committed, set).Map(Some),
                    None: () => IO.pure(Some(new StagedSet(stageId, prefix, [], new StageState(StagePhase.Discarded))))),
                None: () => Marker(SealedSuffix, StagePhase.Sealed).Bind(sealedSet => sealedSet.IsSome ? IO.pure(sealedSet) : Marker(PreparedSuffix, StagePhase.Prepared)))));

        IO<Option<StagedSet>> Marker(string suffix, StagePhase phase)
            => ReadJson(folder + suffix, StagedSet.Codec).Bind(found => found.Traverse(set => Valid(suffix, phase, set)).As());

        IO<StagedSet> Valid(string suffix, StagePhase phase, StagedSet set)
            => IO.lift(
                from valid in Fault.Unless(set.State.Phase == phase && set.StageId == stageId
                    && EntryComparer.Equals(Folder(set.StagePrefix, set.StageId), folder), StorageReason.Corrupt,
                    (Marker: folder + suffix, Expected: phase, Found: set.State.Phase, set.StageId, set.StagePrefix))
                from entries in Entries(stageId, prefix, set.Entries.Map(static entry => (entry.RelativeName, entry.DestinationKey)))
                    .MapFail(error => Fault.Of(StorageReason.Corrupt, (Marker: folder + suffix, error.Message), inner: error))
                from aligned in Fault.Unless(entries.AsEnumerable().SequenceEqual(set.Entries), StorageReason.Corrupt,
                    (Marker: folder + suffix, Stored: set.Entries, Resolved: entries))
                from pointer in set.Pointer.Traverse(held => ValidatePointer(held, entries)).As()
                    .MapFail(error => Fault.Of(StorageReason.Corrupt, (Marker: folder + suffix, error.Message), inner: error))
                select set);
    }

    protected override IO<StagedSet> Write(StagedSet set)
        => set.State.Phase switch {
            StagePhase.Prepared => Written(set, PreparedSuffix, set, StagedSet.Codec),
            StagePhase.Sealed => Written(set, SealedSuffix, set, StagedSet.Codec),
            StagePhase.Committed => Planned(set).Bind(decision => Written(set, DecisionSuffix, decision, s_decision)),
            StagePhase.Published => Written(set, CompletionSuffix, set, StagedSet.Codec),
            StagePhase.Discarded => Written(set, DecisionSuffix, new StageDecision(None), s_decision),
        };

    protected override IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest)
        => owner.Bounded(entries, entry => owner.Head(entry.StagedKey)
            .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, entry.StagedKey))))
            .Bind(held => owner.Digested(held, digest))
            .Map(held => new FileReceipt(entry.DestinationKey, held.Blob.ByteCount, held.Digests[digest], Revision: held.Blob.Revision) { Headers = Some(held.Blob.Headers) }));

    // --- [PUBLICATION]

    private IO<StageDecision> Planned(StagedSet manifest) {
        return from claims in owner.Bounded(manifest.Entries.Zip(manifest.Receipts).Strict(), ClaimEntry)
               from pointer in manifest.Pointer.Traverse(held => Claimed(held.Key, held.Condition)).As()
               select new StageDecision(Some(manifest), claims, pointer);

        IO<Claim> ClaimEntry((StageEntry Entry, FileReceipt Receipt) row)
            => from staged in Source(row.Entry, row.Receipt)
               from claim in Claimed(row.Entry.DestinationKey, manifest.State.Condition)
               select new Claim(claim, staged.Version);
    }

    private IO<Precondition> Claimed(string key, Option<Precondition> when)
        => owner.Tested(key, when).Map(found => found.Match<Precondition>(
            Some: static revision => new Precondition.Matching(revision),
            None: static () => new Precondition.Absent()));

    private IO<ObjectMetadata> Source(StageEntry entry, FileReceipt receipt, Option<string> version = default)
        => owner.Head(entry.StagedKey, version).Bind(found => IO.lift(found.Filter(held => held.Blob.ByteCount == receipt.ByteCount
            && Some(held.Blob.Revision) == receipt.Revision && receipt.Headers.ForAll(headers => headers == held.Blob.Headers))
            .ToFin(Fault.Of(StorageReason.Corrupt, entry.StagedKey))));

    protected override IO<(Seq<FileReceipt> Receipts, Option<Revision> PointerRevision)> Publish(StagedSet committed)
        => from recorded in ReadJson(Folder(committed.StagePrefix, committed.StageId) + DecisionSuffix, s_decision)
           from accepted in IO.lift(recorded.Filter(held => held.Claims.Count == committed.Entries.Count).ToFin(Fault.Of(StorageReason.Corrupt, committed.StageId)))
           from outcomes in owner.Bounded(toSeq(committed.Entries.Zip(committed.Receipts).Zip(accepted.Claims).AsEnumerable().Index()).Strict(), row =>
               Copy(committed.StageId, row.Index, row.Item.First.First, row.Item.First.Second, row.Item.Second).Try().runFin.As())
           from receipts in Settled(outcomes)
           from pointer in committed.Pointer.Traverse(held => Promoted(committed, held, receipts, accepted.Pointer)).As()
           select (receipts, pointer);

    private static IO<Seq<FileReceipt>> Settled(Seq<Fin<FileReceipt>> outcomes) {
        Seq<Error> errors = outcomes.Choose(static result => result.Match(static _ => Option<Error>.None, Some)).Strict();
        Seq<FileReceipt> receipts = outcomes.Choose(static result => result.ToOption()).Strict();
        return errors.IsEmpty ? IO.pure(receipts) : IO.fail<Seq<FileReceipt>>(receipts.IsEmpty
            ? Error.Many(errors) : new StorageFailure(WriteDisposition.Partial, receipts, Error.Many(errors)));
    }

    private IO<FileReceipt> Copy(Guid stageId, int index, StageEntry entry, FileReceipt receipt, Claim claim) {
        string provenance = string.Create(CultureInfo.InvariantCulture, $"{stageId:N}/{index}");
        return Observed(entry.DestinationKey, provenance, held => held.Holds(receipt)).Bind(Resolved);

        IO<FileReceipt> Resolved(Option<Revision> found)
            => found.Match(Some: revision => IO.pure(receipt with { Revision = Some(revision) }), None: CopySource);

        IO<FileReceipt> CopySource()
            => from source in Source(entry, receipt, claim.SourceVersion)
               from revision in new S3Upload(owner, entry.DestinationKey, new UploadBody.Stored(source), source.Blob.Headers,
                   source.Digests.AddOrUpdate(receipt.Digest.Kind, receipt.Digest), Some(claim.When), Some(provenance)).Sent()
               select receipt with { Revision = Some(revision), Headers = Some(source.Blob.Headers) };
    }

    private IO<Revision> Promoted(StagedSet manifest, StagePointer pointer, Seq<FileReceipt> receipts, Option<Precondition> claim) {
        string provenance = $"{manifest.StageId:N}/{nameof(StagePointer)}";
        return Observed(pointer.Key, provenance).Bind(Promote)
            .MapFail(error => new StorageFailure(WriteDisposition.Partial, receipts, error));

        IO<Revision> Promote(Option<Revision> found)
            => found.Match(
                Some: IO.pure,
                None: () => PutJson(pointer.Key, manifest with { State = manifest.State with { Phase = StagePhase.Published, Receipts = receipts } },
                    StagedSet.Codec, claim, Some(provenance)));
    }

    private IO<Option<Revision>> Observed(string key, string provenance, Func<ObjectMetadata, bool>? matches = null)
        => owner.Head(key).Map(found => found.Filter(held => held.Provenance == Some(provenance) && (matches is null || matches(held)))
            .Map(static held => held.Blob.Revision));

    // --- [CLEANUP]

    protected override IO<Unit> Cleanup(Guid stageId, string prefix) {
        string folder = Folder(prefix, stageId);
        string prepared = folder + PreparedSuffix;
        string sealedKey = folder + SealedSuffix;
        string decision = folder + DecisionSuffix;
        return from terminal in owner.Head(folder + CompletionSuffix)
               from journal in terminal.IsSome ? ReadJson(decision, s_decision) : IO.pure(Option<StageDecision>.None)
               let committed = journal.Bind(static accepted => accepted.Committed)
               from marker in terminal.IsSome && committed.IsNone ? ReadJson(sealedKey, StagedSet.Codec) : IO.pure(committed)
               from payload in terminal.IsSome
                   ? IO.pure(marker.Map(sealedSet => sealedSet.Entries.Zip(sealedSet.Receipts)
                       .Choose(static pair => pair.Second.Revision.Map(revision => (pair.First.StagedKey, revision))).Strict()).IfNone([]))
                   : owner.Listed(new Page(Prefix: folder + '/')).Map(static items => items.Map(static item => (item.Key, item.Revision)))
               from removed in owner.Bounded(payload, item => Removed(item.Item1, item.Item2))
               from markers in owner.Bounded(Seq(prepared, sealedKey), key => owner.Head(key).Bind(found => found.Traverse(held => Removed(key, held.Blob.Revision)).As()))
               from decided in owner.Head(decision).Bind(found => found.Traverse(held => Removed(decision, held.Blob.Revision)).As())
               select unit;
    }

    private IO<bool> Removed(string key, Revision revision)
        => owner.Remove(key, Some<Precondition>(new Precondition.Matching(revision)))
            | @catch(StorageReason.Conflict.IsCauseOf, static _ => IO.pure(value: false));

    protected override IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff) {
        string root = prefix.TrimEnd('/') + '/';
        return owner.DirectChildren(root).Map(entries => entries.Choose(entry => entry.StartsWith(root, StringComparison.Ordinal)
            ? Parse(entry.AsSpan(root.Length)) : None).Distinct().Strict());

        static Option<Guid> Parse(ReadOnlySpan<char> name)
            => name.IndexOfAny('/', '.') is > 0 and var separator && Guid.TryParseExact(name[..separator], "N", out Guid id)
                && (name[separator] == '/' || name[separator..] is PreparedSuffix or SealedSuffix or DecisionSuffix) ? Some(id) : None;
    }

    // --- [MARKERS]

    private static string Folder(string prefix, Guid stageId) => $"{prefix.TrimEnd('/')}/{stageId:N}";

    internal static bool Public(string storageKey) {
        ReadOnlySpan<char> key = storageKey.AsSpan();
        ReadOnlySpan<char> name = key[(key.LastIndexOf('/') + 1)..];
        return !name.EndsWith(CompletionSuffix, StringComparison.Ordinal) || !Guid.TryParseExact(name[..^CompletionSuffix.Length], "N", out _);
    }

    private static bool IsMarker(string folder, string key)
        => key.StartsWith(folder, StringComparison.Ordinal) && key.AsSpan(folder.Length) is PreparedSuffix or SealedSuffix or DecisionSuffix;

    private static bool Reserved(string folder, string key)
        => string.Equals(folder, key, StringComparison.Ordinal) || key.StartsWith(folder + '/', StringComparison.Ordinal) || IsMarker(folder, key)
            || string.Equals(folder + LeaseSuffix, key, StringComparison.Ordinal) || string.Equals(folder + CompletionSuffix, key, StringComparison.Ordinal);

    private IO<Option<T>> ReadJson<T>(string key, StoreCodec<T> codec)
        => new BlobRead().Use(owner.Read(key, new BlobRead()).Map(static found => found.Map(static opened => (opened.Metadata.Blob, opened.Content))),
            (_, stream) => codec.Read(stream));

    private IO<Revision> PutJson<T>(string key, T value, StoreCodec<T> codec, Option<Precondition> when, Option<string> provenance = default)
        => IO.lift(() => codec.Encode(value)).Map(static bytes => UploadBody.Of(bytes.Bytes))
            .Bind(body => new S3Upload(owner, key, body, new BlobHeaders(ContentType: MediaTypeNames.Application.Json),
                HashMap<DigestKind, ContentDigest>(), when, provenance).Sent());

    private IO<StagedSet> Written<T>(StagedSet set, string suffix, T value, StoreCodec<T> codec)
        => PutJson(Folder(set.StagePrefix, set.StageId) + suffix, value, codec, WriteConditions.Absent).Map(_ => set)
            | @catch(static error => !StorageFailure.CanReplay(error) || StorageReason.Taken.IsCauseOf(error) || StorageReason.Conflict.IsCauseOf(error),
                error => Read(set.StageId, set.StagePrefix)
                .Bind(found => IO.lift(found.ToFin(error))));
}
