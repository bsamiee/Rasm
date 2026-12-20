using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net.Mime;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.S3.Objects;
using Rasm.S3.Transfers;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.S3.Publication;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class S3StageBackend(Bucket owner, IO<Instant> now) : StageBackend {
    private sealed record StageDecision(Option<StageManifest> Committed);

    private const string PreparedSuffix = ".prepared.json";
    private const string SealedSuffix = ".sealed.json";
    private const string DecisionSuffix = ".decision.json";
    private const string LeaseSuffix = ".lease";

    private static readonly StoreCodec<StageDecision> s_decision = StoreCodec.Json<StageDecision>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    private readonly ConcurrentDictionary<string, StageLease> _leases = new(StringComparer.Ordinal);

    // --- [LEASES]

    internal IO<Unit> Close()
        => IO.lift(() => toSeq(_leases.Values).Strict())
            .Bind(leases => leases.Map<K<IO, Unit>>(Released).PartitionFallible().As())
            .Bind(static outcome => outcome.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(outcome.Fails)));

    protected override IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) {
        string key = Folder(prefix, stageId) + LeaseSuffix;
        return Tracked(key)
            .Bind(existing => existing.Match(
                Some: lease => lease.Run(body, mode is StageGate.Release ? Released(lease) : null),
                None: () => Acquire(key).Using(lease => lease.Run(body),
                    (lease, result) => when(mode is StageGate.Release || result.IsFail, Released(lease)))));
    }

    protected override IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body) {
        string folder = Folder(prefix, stageId);
        string key = folder + LeaseSuffix;
        IO<Option<StageLease>> acquired = Tracked(key).Bind(local => local.IsSome
            ? IO.pure(Option<StageLease>.None)
            : Acquire(key).Map(Some) | @catch(StorageReason.Contended.IsCauseOf, static _ => IO.pure(Option<StageLease>.None)));
        IO<Option<StageManifest>> work = cutoff.Fold(
            body,
            (recover, limit) => owner.Listed(new Page(Prefix: folder)).Bind(items => items.ForAll(meta => meta.UpdatedAt <= limit
                    || !(meta.Key.StartsWith($"{folder}/", StringComparison.Ordinal) || IsMarker(folder, meta.Key)))
                ? recover
                : IO.pure(Option<StageManifest>.None)));
        return acquired.Using(
            owned => owned.Match(Some: lease => lease.Run(work), None: static () => IO.pure(Option<StageManifest>.None)),
            owned => owned.Traverse(Released).As().Map(static _ => unit));
    }

    private IO<Option<StageLease>> Tracked(string key)
        => IO.lift(() => _leases.TryGetValue(key, out StageLease? lease) ? Some(lease) : Option<StageLease>.None)
            .Bind(found => found.Match(
                Some: lease => lease.IsActive.Bind(active => active ? IO.pure(Some(lease)) : Released(lease).Map(static _ => Option<StageLease>.None)),
                None: static () => IO.pure(Option<StageLease>.None)));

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
                    ? Fault.Of(StorageReason.Contended, key, inner: error)
                    : error)
            from lease in IO.lift(() => new StageLease(owner, now, key, revision, expires))
            from started in lease.Start()
            from tracked in IO.lift(() => _leases.TryAdd(key, lease))
            from registered in tracked ? IO.pure(unit) : lease.Release().Bind(_ => IO.fail<Unit>(Fault.Of(StorageReason.Contended, key)))
            select lease).Uninterrupted;

    private IO<Unit> Released(StageLease lease)
        => IO.lift(() => _leases.TryRemove(new KeyValuePair<string, StageLease>(lease.Key, lease)))
            .Bind(removed => removed ? lease.Release() : IO.pure(unit))
            .Uninterrupted;

    // --- [MANIFESTS]

    protected override StringComparer EntryComparer => StringComparer.Ordinal;

    protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries) {
        string folder = Folder(prefix, stageId);
        return from supported in owner.StageConditions
               from root in owner.ValidKey(prefix.TrimEnd('/'))
               from marker in stageId == Guid.Empty && entries.IsEmpty ? root : owner.ValidKey(folder + DecisionSuffix)
               from staged in entries.Traverse(Entry).As()
               select staged;

        Fin<StageEntry> Entry((string RelativeName, string DestinationKey) entry)
            => (Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName)
                        && !entry.DestinationKey.StartsWith($"{folder}/", StringComparison.Ordinal) && !IsMarker(folder, entry.DestinationKey)
                        && !string.Equals(entry.DestinationKey, folder + LeaseSuffix, StringComparison.Ordinal),
                    StorageReason.Invalid,
                    entry),
                owner.ValidKey($"{folder}/{entry.RelativeName}"),
                owner.ValidKey(entry.DestinationKey))
                .Apply((_, staged, destination) => new StageEntry(entry.RelativeName, staged, destination))
                .As();
    }

    protected override Fin<Unit> ValidateCondition(Option<Precondition> when)
        => Fault.Unless(when.ForAll(static held => held is Precondition.Absent), StorageReason.Unsupported, (Engine: typeof(S3Address), When: when));

    protected override IO<Option<StageRecord>> Read(Guid stageId, string prefix) {
        string folder = Folder(prefix, stageId);
        string decision = folder + DecisionSuffix;
        string sealedKey = folder + SealedSuffix;
        string prepared = folder + PreparedSuffix;
        return Markers(folder).Bind(markers => markers switch {
            var held when held.Contains(decision) => ReadJson(decision, s_decision).Bind(Decided),
            var held when held.Contains(sealedKey) => ReadJson(sealedKey, StageManifest.Codec).Bind(Active<StageState.Sealed>),
            var held when held.Contains(prepared) => ReadJson(prepared, StageManifest.Codec).Bind(Active<StageState.Prepared>),
            _ => IO.pure(Option<StageRecord>.None),
        });

        IO<Option<StageRecord>> Decided(StageDecision held)
            => held.Committed.Match(
                Some: Active<StageState.Committed>,
                None: static () => IO.pure(Some<StageRecord>(new StageRecord.Discarded())));

        IO<Option<StageRecord>> Active<TState>(StageManifest manifest) where TState : StageState
            => IO.lift(
                from valid in Fault.Unless(
                    manifest.State is TState && manifest.StageId == stageId && string.Equals(Folder(manifest.StagePrefix, stageId), folder, StringComparison.Ordinal)
                        && !manifest.Entries.IsEmpty,
                    StorageReason.Corrupt,
                    folder)
                from condition in ValidateCondition(manifest.State is StageState.Committed committed ? committed.Condition : None)
                from entries in Entries(stageId, prefix, manifest.Entries.Map(static entry => (entry.RelativeName, entry.DestinationKey)))
                    .MapFail(error => Fault.Of(StorageReason.Corrupt, folder, inner: error))
                from aligned in Fault.Unless(entries == manifest.Entries, StorageReason.Corrupt, folder)
                select Some<StageRecord>(new StageRecord.Active(manifest)));
    }

    protected override IO<StageRecord> Write(StageManifest manifest) {
        string folder = Folder(manifest.StagePrefix, manifest.StageId);
        StageRecord active = new StageRecord.Active(manifest);
        return Written(manifest.StageId, manifest.StagePrefix, manifest.State switch {
            StageState.Prepared => WriteJson(folder + PreparedSuffix, manifest, StageManifest.Codec).Map(_ => active),
            StageState.Sealed =>
                from sealedSet in WriteJson(folder + SealedSuffix, manifest, StageManifest.Codec)
                from markers in Markers(folder)
                from result in markers.Contains(folder + DecisionSuffix) || !markers.Contains(folder + PreparedSuffix)
                    ? owner.Remove(folder + SealedSuffix, None)
                        .Bind(_ => Read(manifest.StageId, manifest.StagePrefix))
                        .Map(static found => found.IfNone(static () => new StageRecord.Discarded()))
                    : IO.pure(active)
                select result,
            StageState.Committed => WriteJson(folder + DecisionSuffix, new StageDecision(Some(manifest)), s_decision).Map(_ => active),
        });
    }

    protected override IO<StageRecord> MarkDiscarded(Guid stageId, string prefix)
        => Written(
            stageId,
            prefix,
            WriteJson(Folder(prefix, stageId) + DecisionSuffix, new StageDecision(None), s_decision).Map<StageRecord>(static _ => new StageRecord.Discarded()));

    protected override IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest)
        => owner.Bounded(
            entries,
            entry => owner.Head(entry.StagedKey)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, entry.StagedKey))))
                .Bind(held => owner.Digested(held, digest))
                .Map(held => new FileReceipt(entry.DestinationKey, held.Blob.ByteCount, held.Digests[digest], Revision: held.Blob.Revision)));

    protected override IO<Seq<(StageEntry Entry, FileReceipt Receipt)>> VerifyEntries(StageManifest manifest, Seq<FileReceipt> receipts, Option<Precondition> when)
        => owner.Bounded(manifest.Entries.Zip(receipts), row => Verified(row.First, row.Second, when)).Map(static pending => pending.Somes());

    private IO<Option<(StageEntry Entry, FileReceipt Receipt)>> Verified(StageEntry entry, FileReceipt receipt, Option<Precondition> when)
        => (owner.Head(entry.DestinationKey), owner.Head(entry.StagedKey))
            .Apply(static (destination, staged) => (Destination: destination, Staged: staged))
            .As()
            .Bind(pair => pair.Destination.Exists(held => held.Holds(receipt))
                ? IO.pure(Option<(StageEntry Entry, FileReceipt Receipt)>.None)
                : IO.lift((Fault.Unless(pair.Destination.IsNone || when.IsNone, StorageReason.Taken, entry.DestinationKey),
                        Staged(pair.Staged, entry, receipt))
                    .Apply((_, _) => Some((Entry: entry, Receipt: receipt)))
                    .As()));

    private static Fin<ObjectMetadata> Staged(Option<ObjectMetadata> found, StageEntry entry, FileReceipt receipt)
        => found.Filter(held => held.Blob.ByteCount == receipt.ByteCount && Some(held.Blob.Revision) == receipt.Revision)
            .ToFin(Fault.Of(StorageReason.Corrupt, entry.StagedKey));

    protected override IO<Seq<FileReceipt>> PublishEntries(StageManifest manifest, Seq<(StageEntry Entry, FileReceipt Receipt)> pending, Option<Precondition> when) {
        FrozenSet<string> pendingKeys = pending.Map(static row => row.Entry.DestinationKey).ToFrozenSet(StringComparer.Ordinal);
        Seq<FileReceipt> receipts = manifest.State switch {
            StageState.Sealed { Receipts: var held } => held,
            StageState.Committed { Receipts: var held } => held,
            StageState.Prepared => [],
        };
        return owner.Bounded(manifest.Entries.Zip(receipts), row => pendingKeys.Contains(row.First.DestinationKey)
            ? CopyEntry(row.First, row.Second, when)
            : Published(row.First, row.Second));

        IO<FileReceipt> Published(StageEntry entry, FileReceipt receipt)
            => owner.Head(entry.DestinationKey).Bind(found => found.Filter(held => held.Holds(receipt)).Match(
                Some: held => IO.pure(receipt with { Revision = Some(held.Blob.Revision) }),
                None: () => CopyEntry(entry, receipt, when)));
    }

    protected override IO<Unit> Cleanup(Guid stageId, string prefix) {
        string folder = Folder(prefix, stageId);
        string decision = folder + DecisionSuffix;
        return from listed in (owner.Listed(new Page(Prefix: $"{folder}/")), owner.Listed(new Page(Prefix: $"{folder}.")))
                   .Apply(static (payloads, markers) => (Payloads: payloads, Markers: markers))
                   .As()
               let keys = listed.Markers.Map(static meta => meta.Key).Filter(key => IsMarker(folder, key)).Strict()
               let older = keys.Filter(key => !string.Equals(key, decision, StringComparison.Ordinal))
               from removed in owner.RemoveAll(listed.Payloads.Map(static meta => meta.Key) + older)
               from finished in when(keys.Exists(key => string.Equals(key, decision, StringComparison.Ordinal)), owner.Remove(decision, None).Map(static _ => unit)).As()
               select unit;
    }

    protected override IO<Seq<Guid>> DiscoverStale(string prefix, Option<Instant> cutoff) {
        string root = $"{prefix.TrimEnd('/')}/";
        return owner.DirectChildren(root).Map(entries => entries.Choose(Stage).Distinct().Strict());

        Option<Guid> Stage(string entry)
            => entry.StartsWith(root, StringComparison.Ordinal) ? Parse(entry.AsSpan(root.Length)) : None;

        static Option<Guid> Parse(ReadOnlySpan<char> suffix)
            => suffix.IndexOfAny('/', '.') is > 0 and var stop && Guid.TryParseExact(suffix[..stop], "N", out Guid id)
                && (suffix[stop] == '/' || suffix[stop..] is PreparedSuffix or SealedSuffix or DecisionSuffix or LeaseSuffix) ? Some(id) : None;
    }

    private IO<FrozenSet<string>> Markers(string folder)
        => owner.Listed(new Page(Prefix: $"{folder}."))
            .Map(static listed => listed.Map(static meta => meta.Key).ToFrozenSet(StringComparer.Ordinal));

    private static string Folder(string prefix, Guid stageId) => $"{prefix.TrimEnd('/')}/{stageId:N}";

    private static bool IsMarker(string folder, string key) => key.StartsWith(folder, StringComparison.Ordinal) && key.AsSpan(folder.Length) is PreparedSuffix or SealedSuffix or DecisionSuffix;

    private IO<T> ReadJson<T>(string key, StoreCodec<T> codec)
        => owner.Read(key, new BlobRead.Full())
            .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.PreconditionFailed, key))))
            .Map(static opened => opened.Content)
            .Using(codec.Read);

    private IO<Unit> WriteJson<T>(string key, T value, StoreCodec<T> codec)
        => IO.lift(() => codec.Encode(value)).Map(static bytes => UploadBody.Of(bytes.Bytes))
            .Bind(body => new S3Upload(
                    owner,
                    key,
                    body,
                    new BlobHeaders(ContentType: MediaTypeNames.Application.Json),
                    HashMap<DigestKind, ContentDigest>(),
                    WriteConditions.Absent)
                .Sent())
            .Map(static _ => unit);

    private IO<StageRecord> Written(Guid stageId, string prefix, IO<StageRecord> write) {
        return write | @catch(StorageReason.Taken.IsCauseOf, Winner);

        IO<StageRecord> Winner(Error error) => Read(stageId, prefix).Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.PreconditionFailed, (Stage: stageId, Prefix: prefix), inner: error))));
    }

    private IO<FileReceipt> CopyEntry(StageEntry entry, FileReceipt receipt, Option<Precondition> when) {
        return from found in owner.Head(entry.StagedKey)
               from staged in IO.lift(Staged(found, entry, receipt))
               from revision in new S3Upload(
                       owner,
                       entry.DestinationKey,
                       new UploadBody.Stored(staged),
                       staged.Blob.Headers,
                       staged.Digests.AddOrUpdate(receipt.Digest.Kind, receipt.Digest),
                       when)
                   .Sent() | @catch(StorageReason.Taken.IsCauseOf, Winner)
               select receipt with { Revision = Some(revision) };

        IO<Revision> Winner(Error error)
            => owner.Head(entry.DestinationKey)
                .Bind(dest => IO.lift(dest.Filter(held => held.Holds(receipt)).Map(static held => held.Blob.Revision).ToFin(error)));
    }
}
