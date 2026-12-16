using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net.Mime;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Amazon.S3.Model;
using NodaTime;
using NodaTime.Text;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class S3StageBackend(Bucket owner) : StageBackend {
    private sealed record StageDecision(Option<StageManifest> Committed);

    private const string PreparedSuffix = ".prepared.json";
    private const string SealedSuffix = ".sealed.json";
    private const string DecisionSuffix = ".decision.json";
    private const string LeaseSuffix = ".lease";

    private static readonly JsonSerializerOptions s_json = StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver());

    private readonly ConcurrentDictionary<string, StageLease> _leases = new(StringComparer.Ordinal);

    // --- [LEASES]

    internal IO<Unit> Close()
        => IO.lift(() => toSeq(_leases.Values).Strict())
            .Bind(leases => leases.Map<K<IO, Unit>>(Released).PartitionFallible().As())
            .Bind(static outcome => outcome.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(outcome.Fails)));

    protected override IO<T> Gate<T>(Guid stageId, string prefix, StageGate mode, IO<T> body) {
        string key = Folder(prefix, stageId) + LeaseSuffix;
        IO<T> acquired = use(Acquire(key), Released).Bind(lease => lease.Run(body));
        return Tracked(key)
            .Bind(existing => existing.Match(
                Some: lease => lease.Run(body, mode is StageGate.Release ? Released(lease) : null),
                None: () => mode is StageGate.Release ? acquired.Bracket() : acquired.BracketFail()));
    }

    protected override IO<Option<StageManifest>> Recovering(Guid stageId, string prefix, Option<Instant> cutoff, IO<Option<StageManifest>> body) {
        string folder = Folder(prefix, stageId);
        string key = folder + LeaseSuffix;
        IO<Option<StageLease>> acquired = Tracked(key).Bind(local => local.IsSome
            ? IO.pure(Option<StageLease>.None)
            : Acquire(key).Map(Some) | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(Option<StageLease>.None)));
        IO<Option<StageManifest>> work = cutoff.Fold(
            body,
            (recover, limit) => owner.Listed(new Page(Prefix: folder)).Bind(items => items.ForAll(meta => meta.UpdatedAt <= limit
                    || !(meta.Key.StartsWith($"{folder}/", StringComparison.Ordinal) || IsMarker(folder, meta.Key)))
                ? recover
                : IO.pure(Option<StageManifest>.None)));
        return use(acquired, lease => lease.Traverse(Released).As().Map(static _ => unit))
            .Bind(owned => owned.Match(Some: lease => lease.Run(work), None: static () => IO.pure(Option<StageManifest>.None)))
            .Bracket();
    }

    private IO<Option<StageLease>> Tracked(string key)
        => IO.lift(() => _leases.TryGetValue(key, out StageLease? lease) ? Some(lease) : Option<StageLease>.None)
            .Bind(found => found.Exists(static lease => !lease.Active)
                ? found.Traverse(Released).As().Map(static _ => Option<StageLease>.None)
                : IO.pure(found));

    private IO<StageLease> Acquire(string key)
        => (from held in owner.Head(key, response => StageLease.Read(key, response))
            let at = owner.UtcNow
            from condition in IO.lift(held.Match(
                Some: row => Fault.Unless(row.Expires <= at, DataReason.Contended, (Key: key, row.Expires))
                    .Map<Precondition>(_ => new Precondition.Matching(row.Revision)),
                None: static () => new Precondition.Absent()))
            let expires = at + NodaTime.Duration.FromTimeSpan(owner.LeaseDuration)
            from revision in StageLease.Put(owner, key, condition, expires)
                .MapFail(error => DataReason.Taken.IsCauseOf(error) || DataReason.Conflict.IsCauseOf(error)
                    ? Fault.Of(DataReason.Contended, key, inner: error)
                    : error)
            from lease in IO.lift(() => new StageLease(owner, key, revision, expires))
            from started in lease.Start()
            from tracked in IO.lift(() => _leases.TryAdd(key, lease))
            from registered in tracked ? IO.pure(unit) : lease.Release().Bind(_ => IO.fail<Unit>(Fault.Of(DataReason.Contended, key)))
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
               from root in S3Interpreter.Key(prefix.TrimEnd('/'))
               from marker in stageId == Guid.Empty && entries.IsEmpty ? root : S3Interpreter.Key(folder + DecisionSuffix)
               from staged in entries.Traverse(Entry).As()
               select staged;

        Fin<StageEntry> Entry((string RelativeName, string DestinationKey) entry)
            => (Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName)
                        && !entry.DestinationKey.StartsWith($"{folder}/", StringComparison.Ordinal) && !IsMarker(folder, entry.DestinationKey)
                        && !string.Equals(entry.DestinationKey, folder + LeaseSuffix, StringComparison.Ordinal),
                    DataReason.Invalid,
                    entry),
                S3Interpreter.Key($"{folder}/{entry.RelativeName}"),
                S3Interpreter.Key(entry.DestinationKey))
                .Apply((_, staged, destination) => new StageEntry(entry.RelativeName, staged, destination))
                .As();
    }

    protected override Fin<Unit> ValidateCondition(Option<Precondition> when)
        => Fault.Unless(when.ForAll(static held => held is Precondition.Absent), DataReason.Unsupported, (Engine: typeof(S3Address), When: when));

    protected override IO<Option<StageRecord>> Read(Guid stageId, string prefix) {
        string folder = Folder(prefix, stageId);
        string decision = folder + DecisionSuffix;
        string sealedKey = folder + SealedSuffix;
        string prepared = folder + PreparedSuffix;
        return Markers(folder).Bind(markers => markers switch {
            var held when held.Contains(decision) => ReadJson<StageDecision>(decision).Bind(Decided),
            var held when held.Contains(sealedKey) => ReadJson<StageManifest>(sealedKey).Bind(Active<StageState.Sealed>),
            var held when held.Contains(prepared) => ReadJson<StageManifest>(prepared).Bind(Active<StageState.Prepared>),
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
                    DataReason.Corrupt,
                    folder)
                from condition in ValidateCondition(manifest.State is StageState.Committed committed ? committed.Condition : None)
                from entries in Entries(stageId, prefix, manifest.Entries.Map(static entry => (entry.RelativeName, entry.DestinationKey)))
                    .MapFail(error => Fault.Of(DataReason.Corrupt, folder, inner: error))
                from aligned in Fault.Unless(entries == manifest.Entries, DataReason.Corrupt, folder)
                select Some<StageRecord>(new StageRecord.Active(manifest)));
    }

    protected override IO<StageRecord> Write(StageManifest manifest) {
        string folder = Folder(manifest.StagePrefix, manifest.StageId);
        StageRecord active = new StageRecord.Active(manifest);
        return Written(manifest.StageId, manifest.StagePrefix, manifest.State switch {
            StageState.Prepared => WriteJson(folder + PreparedSuffix, manifest).Map(_ => active),
            StageState.Sealed =>
                from sealedSet in WriteJson(folder + SealedSuffix, manifest)
                from markers in Markers(folder)
                from result in markers.Contains(folder + DecisionSuffix) || !markers.Contains(folder + PreparedSuffix)
                    ? owner.Remove(folder + SealedSuffix, None)
                        .Bind(_ => Read(manifest.StageId, manifest.StagePrefix))
                        .Map(static found => found.IfNone(static () => new StageRecord.Discarded()))
                    : IO.pure(active)
                select result,
            StageState.Committed => WriteJson(folder + DecisionSuffix, new StageDecision(Some(manifest))).Map(_ => active),
        });
    }

    protected override IO<StageRecord> MarkDiscarded(Guid stageId, string prefix)
        => Written(
            stageId,
            prefix,
            WriteJson(Folder(prefix, stageId) + DecisionSuffix, new StageDecision(None)).Map<StageRecord>(static _ => new StageRecord.Discarded()));

    protected override IO<Seq<FileReceipt>> SealEntries(Guid stageId, string prefix, Seq<StageEntry> entries, DigestKind digest)
        => owner.Bounded(
            entries,
            entry => owner.Head(entry.StagedKey)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, entry.StagedKey))))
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
                : IO.lift((Fault.Unless(pair.Destination.IsNone || when.IsNone, DataReason.Taken, entry.DestinationKey),
                        Staged(pair.Staged, entry, receipt))
                    .Apply((_, _) => Some((Entry: entry, Receipt: receipt)))
                    .As()));

    private static Fin<ObjectMetadata> Staged(Option<ObjectMetadata> found, StageEntry entry, FileReceipt receipt)
        => found.Filter(held => held.Blob.ByteCount == receipt.ByteCount && Some(held.Blob.Revision) == receipt.Revision)
            .ToFin(Fault.Of(DataReason.Corrupt, entry.StagedKey));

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
        return owner.Pages(root, pages => pages.ListObjectsV2(new ListObjectsV2Request { BucketName = owner.Name, Prefix = root, Delimiter = "/" }).Responses)
            .Map(responses => responses.Bind(Keys).Choose(Stage).Distinct().Strict());

        static Seq<string> Keys(ListObjectsV2Response page) => toSeq(page.CommonPrefixes ?? []) + toSeq(page.S3Objects ?? []).Map(static item => item.Key);

        Option<Guid> Stage(string entry) {
            ReadOnlySpan<char> rest = entry.AsSpan(root.Length);
            int stop = rest.IndexOfAny('/', '.');
            return stop > 0 && Guid.TryParseExact(rest[..stop], "N", out Guid id)
                && (rest[stop] == '/' || rest[stop..] is PreparedSuffix or SealedSuffix or DecisionSuffix or LeaseSuffix)
                ? Some(id)
                : None;
        }
    }

    private IO<FrozenSet<string>> Markers(string folder)
        => owner.Listed(new Page(Prefix: $"{folder}."))
            .Map(static listed => listed.Map(static meta => meta.Key).ToFrozenSet(StringComparer.Ordinal));

    private static string Folder(string prefix, Guid stageId) => $"{prefix.TrimEnd('/')}/{stageId:N}";

    private static bool IsMarker(string folder, string key)
        => key.StartsWith(folder, StringComparison.Ordinal) && key.AsSpan(folder.Length) is PreparedSuffix or SealedSuffix or DecisionSuffix;

    private IO<T> ReadJson<T>(string key)
        => (from found in owner.Read(key, new BlobRead.Full())
            from opened in IO.lift(found.ToFin(Fault.Of(DataReason.PreconditionFailed, key)))
            from content in useAsync(IO.pure(opened.Content))
            from decoded in IO.liftVAsync(env => JsonSerializer.DeserializeAsync<T>(content, s_json, env.Token))
                .MapFail(error => error.HasException<JsonException>() ? Fault.Of(DataReason.Unreadable, (Key: key, Type: typeof(T)), inner: error) : error)
            from value in IO.lift(Optional(decoded).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Type: typeof(T)))))
            select value).Bracket();

    private IO<Unit> WriteJson<T>(string key, T value)
        => IO.lift(() => UploadBody.Of(JsonSerializer.SerializeToUtf8Bytes(value, s_json)))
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
        return write | @catch(DataReason.Taken.IsCauseOf, Winner);

        IO<StageRecord> Winner(Error error)
            => Read(stageId, prefix).Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.PreconditionFailed, (Stage: stageId, Prefix: prefix), inner: error))));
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
                   .Sent() | @catch(DataReason.Taken.IsCauseOf, Winner)
               select receipt with { Revision = Some(revision) };

        IO<Revision> Winner(Error error)
            => owner.Head(entry.DestinationKey)
                .Bind(dest => IO.lift(dest.Filter(held => held.Holds(receipt)).Map(static held => held.Blob.Revision).ToFin(error)));
    }

    // --- [RENEWAL]

    private sealed class StageLease : IDisposable {
        private const string Expiration = "lease-expires";

        private readonly Bucket _owner;
        private readonly CancellationTokenSource _stop = new();
        private readonly CancellationToken _lifetime;
        private Option<ForkIO<Unit>> _renewing;
        private readonly Atom<(Revision Revision, Instant Expires)> _held;
        private int _busy;

        internal StageLease(Bucket owner, string key, Revision revision, Instant expires)
            => (_owner, Key, _held, _lifetime) = (owner, key, Atom((Revision: revision, Expires: expires)), _stop.Token);

        internal string Key { get; }

        internal bool Active => !_lifetime.IsCancellationRequested && _owner.UtcNow < _held.Value.Expires;

        internal static Fin<(Revision Revision, Instant Expires)> Read(string key, GetObjectMetadataResponse response)
            => (ObjectMetadata.Tag(key, response.ETag),
                    Optional(response.Metadata[Expiration])
                        .Bind(text => InstantPattern.ExtendedIso.Parse(text) is { Success: true } parsed ? Some(parsed.Value) : None)
                        .ToFin(Fault.Of(DataReason.Corrupt, key)))
                .Apply(static (revision, expires) => (revision, expires))
                .As();

        internal static IO<Revision> Put(Bucket owner, string key, Precondition condition, Instant expires)
            => IO.lift(static () => UploadBody.Of(Guid.NewGuid().ToByteArray()))
                .Bind(body => new S3Upload(
                    owner,
                    key,
                    body,
                    new BlobHeaders(Metadata: Map((Expiration, InstantPattern.ExtendedIso.Format(expires)))),
                    HashMap<DigestKind, ContentDigest>(),
                    Some(condition)).Whole());

        internal IO<T> Run<T>(IO<T> body, IO<Unit>? completed = null) => IO.liftVAsync(env => RunAsync(body, completed ?? IO.pure(unit), env.Token));

        private async ValueTask<T> RunAsync<T>(IO<T> body, IO<Unit> completed, CancellationToken token) {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, _lifetime);
            await IO.lift(Fault.Unless(Interlocked.CompareExchange(ref _busy, 1, 0) is 0, DataReason.Contended, Key)).RunAsync(token).ConfigureAwait(false);
            try {
                await IO.lift(Fault.Unless(Active, DataReason.Contended, Key)).RunAsync(token).ConfigureAwait(false);
                return await body.RunAsync(linked.Token).ConfigureAwait(false);
            } catch (OperationCanceledException) when (_lifetime.IsCancellationRequested && !token.IsCancellationRequested) {
                return await IO.fail<T>(Fault.Of(DataReason.Contended, Key)).RunAsync(token).ConfigureAwait(false);
            } finally {
                try {
                    _ = await completed.RunAsync(CancellationToken.None).ConfigureAwait(false);
                } finally {
                    Volatile.Write(ref _busy, 0);
                }
            }
        }

        internal IO<Unit> Release()
            => (from stopped in IO.liftAsync(() => _stop.CancelAsync().ToUnit())
                from renewed in _renewing.Traverse(static fork => fork.Await).As()
                from deleted in _owner.Remove(Key, Some<Precondition>(new Precondition.Matching(_held.Value.Revision)))
                    | @catch(DataReason.Conflict.IsCauseOf, static _ => IO.pure(value: false))
                select unit).Ensuring(IO.lift(Dispose));

        public void Dispose() => _stop.Dispose();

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
            => from at in IO.lift(() => _owner.UtcNow)
               let remaining = (held.Expires - at).ToTimeSpan()
               from active in IO.lift(Fault.Unless(remaining > TimeSpan.Zero, DataReason.Contended, Key))
               let expires = at + NodaTime.Duration.FromTimeSpan(_owner.LeaseDuration)
               from revision in Put(_owner, Key, new Precondition.Matching(held.Revision), expires).Timeout(remaining)
               from updated in _held.SwapIO(_ => (revision, expires))
               select unit;
    }
}
