using System.Collections.Generic;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal static class WriteConditions {
    internal static Option<Precondition> Absent { get; } = Some<Precondition>(new Precondition.Absent());

    extension(Option<Precondition> when) {
        internal string? IfMatch => when.Bind(static held => held is Precondition.Matching { Revision: var revision } ? Some(revision.To()) : None).ValueUnsafe();

        internal string? IfNoneMatch => when.Exists(static held => held is Precondition.Absent) ? "*" : null;

        internal DataReason Refusal => when.Map(static held => held is Precondition.Absent ? DataReason.Taken : DataReason.Conflict).IfNone(DataReason.PreconditionFailed);

        internal Fin<Option<Precondition>> Stated
            => Fault
                .Unless(when.ForAll(static held => held is Precondition.Absent or Precondition.Matching), DataReason.Unsupported, (Engine: typeof(S3Address), When: when))
                .Map(_ => when);
    }
}

internal sealed record ObjectMetadata(BlobMeta Blob, HashMap<DigestKind, ContentDigest> Digests) {
    private const string MetadataPrefix = "x-amz-meta-";
    private const string DigestPrefix = "digest-";

    internal bool Holds(FileReceipt receipt) => Blob.ByteCount == receipt.ByteCount && Digests.Find(receipt.Digest.Kind) == Some(receipt.Digest);

    private static string Field(string name) => name.StartsWith(MetadataPrefix, StringComparison.OrdinalIgnoreCase) ? name[MetadataPrefix.Length..] : name;

    internal static string Name(DigestKind kind) => DigestPrefix + kind.Key;

    internal static Fin<BlobHeaders> Validated(BlobHeaders headers) {
        Seq<(string Name, string Field, string Value)> fields = toSeq(headers.Metadata.Pairs)
            .Map(static pair => (Name: pair.Key, Field: Field(pair.Key), pair.Value))
            .Strict();
        return Fault.Unless(
                (headers.ContentType.ToSeq() + headers.ContentEncoding.ToSeq() + fields.Map(static item => item.Value))
                    .ForAll(static text => !text.AsSpan().ContainsAnyExceptInRange(' ', '~'))
                    && fields.ForAll(static item => NameValueHeaderValue.TryParse(item.Name, out NameValueHeaderValue? token)
                        && token.Value is null && string.Equals(token.Name, item.Name, StringComparison.Ordinal)
                        && item.Field.Length > 0 && !item.Field.StartsWith(MetadataPrefix, StringComparison.OrdinalIgnoreCase)
                        && !item.Field.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase))
                    && fields.Map(static item => item.Field).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == fields.Count,
                DataReason.Invalid,
                headers)
            .Map(_ => headers with { Metadata = toMap(fields.Map(static item => (item.Field, item.Value))) });
    }

    internal static Fin<Revision> Tag(string key, string? etag) => Optional(etag).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(Revision)))).Bind(Revision.From);

    internal static Fin<BlobMeta> Listed(string key, string? etag, DateTime? modified, long? byteCount)
        => (Tag(key, etag),
                Optional(modified).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.UpdatedAt)))),
                Optional(byteCount).Filter(static count => count >= 0).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.ByteCount)))))
            .Apply((revision, at, count) => new BlobMeta(key, count, None, revision, at.ToUniversalTime().ToInstant(), new BlobHeaders()))
            .As();

    internal static Fin<ObjectMetadata> From(string key, string? etag, DateTime? modified, long byteCount, HeadersCollection headers, MetadataCollection metadata)
        => (Listed(key, etag, modified, byteCount),
                toSeq(DigestKind.Items)
                    .Choose(kind => Optional(metadata[Name(kind)]).Map(text => (Kind: kind, Text: text)))
                    .Traverse(entry => Stated(key, entry.Kind, entry.Text))
                    .As())
            .Apply((listed, digests) => new ObjectMetadata(
                listed with {
                    Digest = digests.Find(digest => key.EndsWith(digest.Hex, StringComparison.Ordinal)) || digests.Head,
                    Headers = new BlobHeaders(
                        Optional(headers.ContentType),
                        Optional(headers.ContentEncoding),
                        toMap(toSeq(metadata.Keys)
                            .Map(name => (Name: Field(name), Value: metadata[name]))
                            .Filter(static entry => !entry.Name.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase)))),
                },
                toHashMap(digests.Map(static digest => (digest.Kind, digest)))))
            .As();

    private static Fin<ContentDigest> Stated(string key, DigestKind kind, string text)
        => ContentDigest.TryParse(text, CultureInfo.InvariantCulture, out ContentDigest? digest) && digest.Kind == kind
            ? digest
            : Fault.Of(DataReason.Corrupt, (Key: key, Kind: kind, Text: text));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class S3Interpreter(IO<Instant> now, Bucket objects, Option<(Atom<Seq<string>> Keys, Atom<FrozenSet<string>> Deleted)> batch = default)
    : StoreInterpreter(now) {
    protected override StageBackend Staging { get; } = new S3StageBackend(objects);

    internal Bucket Objects { get; } = objects;

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Batch | StoreCapabilities.BatchMatching | StoreCapabilities.BatchStreams
            | StoreCapabilities.Blobs | StoreCapabilities.PresignBlob | StoreCapabilities.Stages;

    public override ValueTask DisposeAsync() {
        if (batch.IsNone)
            Objects.Dispose();

        return base.DisposeAsync();
    }

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from pending in IO.lift(static () => (Keys: Atom(Seq<string>()), Deleted: Atom(FrozenSet<string>.Empty)))
           from read in IO.lift(() => plan(new S3Interpreter(Now, Objects, Some(pending)))).Flatten()
           let keys = pending.Keys.Value.Distinct().Strict()
           from found in Objects.Bounded(keys, key => Objects.Tested(key, None).Map(revision => revision.Map(_ => key)))
           let existing = found.Somes().Strict()
           from removed in Objects.RemoveAll(existing)
           let deleted = existing.ToFrozenSet(StringComparer.Ordinal)
           from stored in pending.Deleted.SwapIO(_ => deleted)
           from result in read
           select result;

    internal static IO<IO<T>> Staged<T>(IO<T> effect) => effect.Map(static value => IO.pure(value));

    private static Fin<IO<IO<T>>> Plan<T>(Fin<IO<T>> plan) => plan.Map(Staged);

    internal static Fin<string> Key(string key) => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(key) <= 1024, DataReason.Invalid, key).Map(_ => key);

    // --- [BLOBS]

    protected override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key)
        => Plan(Key(key).Map(valid => Objects.Head(valid).Map(static found => found.Map(static held => held.Blob))));

    protected override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Plan(Key(key).Map(valid => Objects.Read(valid, read).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content)))));

    protected override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Plan(S3Upload.Write(Objects, target, source, headers, when));

    protected override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => (Key(key), when.Stated)
            .Apply((valid, condition) => batch.Filter(_ => condition.IsNone).Match(
                Some: pending => pending.Keys.SwapIO(keys => keys.Add(valid))
                    .Map(_ => IO.lift(() => pending.Deleted.Value.Contains(valid))),
                None: () => Staged(Objects.Delete(valid, condition))))
            .As();

    protected override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page) => Staged(Objects.Listed(page));

    protected override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Plan((Key(key), Fault.Unless(expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7), DataReason.Invalid, (Key: key, Expiry: expiry)))
            .Apply((valid, _) =>
                from at in Now
                from signed in Objects.Send(valid, (s3, _) => s3.GetPreSignedURLAsync(new GetPreSignedUrlRequest {
                    BucketName = Objects.Name,
                    Key = valid,
                    Verb = method switch {
                        PresignMethod.Get => HttpVerb.GET,
                        PresignMethod.Put => HttpVerb.PUT,
                    },
                    Expires = (at + expiry).ToDateTimeUtc(),
                    Protocol = Objects.Protocol,
                }))
                select new Uri(signed, new UriCreationOptions { DangerousDisablePathAndQueryCanonicalization = true }))
            .As());

    // --- [STAGING]

    private sealed class S3StageBackend(Bucket owner) : StageBackend {
        private sealed record StageDecision(Option<StageManifest> Committed);

        private const string PreparedSuffix = ".prepared.json";
        private const string SealedSuffix = ".sealed.json";
        private const string DecisionSuffix = ".decision.json";

        private static readonly JsonSerializerOptions s_json = StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver());

        protected override StringComparer EntryComparer => StringComparer.Ordinal;

        protected override Fin<Seq<StageEntry>> Validate(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries) {
            string folder = Folder(prefix, stageId);
            return from root in Key(prefix.TrimEnd('/'))
                   from marker in stageId == Guid.Empty && entries.IsEmpty ? root : Key(folder + DecisionSuffix)
                   from staged in entries.Traverse(Entry).As()
                   select staged;

            Fin<StageEntry> Entry((string RelativeName, string DestinationKey) entry)
                => (Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName)
                            && !entry.DestinationKey.StartsWith($"{folder}/", StringComparison.Ordinal) && !IsMarker(folder, entry.DestinationKey),
                        DataReason.Invalid,
                        entry),
                    Key($"{folder}/{entry.RelativeName}"),
                    Key(entry.DestinationKey))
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
                .Map(responses => responses.Bind(Keys).Choose(Stage).Distinct().Strict())
                .Bind(Candidates);

            static Seq<string> Keys(ListObjectsV2Response page) => toSeq(page.CommonPrefixes ?? []) + toSeq(page.S3Objects ?? []).Map(static item => item.Key);

            Option<Guid> Stage(string entry) {
                ReadOnlySpan<char> rest = entry.AsSpan(root.Length);
                int stop = rest.IndexOfAny('/', '.');
                return stop > 0 && Guid.TryParseExact(rest[..stop], "N", out Guid id)
                    && (rest[stop] == '/' || IsMarker(Folder(prefix, id), entry))
                    ? Some(id)
                    : None;
            }

            IO<Seq<Guid>> Candidates(Seq<Guid> ids)
                => cutoff.Match(
                    Some: limit => owner.Bounded(ids, stageId => Stale(stageId, limit)).Map(static found => found.Somes()),
                    None: () => IO.pure(ids));

            IO<Option<Guid>> Stale(Guid stageId, Instant limit) {
                string folder = Folder(prefix, stageId);
                return owner.Listed(new Page(Prefix: folder))
                    .Map(items => items.ForAll(meta => meta.UpdatedAt <= limit
                            || !(meta.Key.StartsWith($"{folder}/", StringComparison.Ordinal) || IsMarker(folder, meta.Key)))
                        ? Some(stageId)
                        : None);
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
    }
}

internal sealed class Bucket(S3Address address, Protocol protocol, TransferUtilityConfig config, AmazonS3Client client) : IDisposable {
    private readonly TransferUtility _transfers = new(client, config);
    private readonly SemaphoreSlim _probeGate = new(1, 1);
    private readonly Atom<Option<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)>> _probed =
        Atom(Option<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)>.None);

    internal string Name => address.Bucket;

    internal Protocol Protocol { get; } = protocol;

    internal long PartSize => config.MinSizeBeforePartUpload;

    internal ChecksumAlgorithm? Algorithm
        => address.RequestChecksumCalculation switch {
            RequestChecksumCalculation.WHEN_SUPPORTED => ChecksumAlgorithm.CRC64NVME,
            RequestChecksumCalculation.WHEN_REQUIRED => null,
        };

    public void Dispose() {
        _probeGate.Dispose();
        _transfers.Dispose();
        client.Dispose();
    }

    // --- [REQUESTS]

    internal IO<TResponse> Send<TResponse>(string subject, Func<AmazonS3Client, CancellationToken, Task<TResponse>> request, Option<DataReason> refusal = default)
        => Answered(subject, IO.liftAsync(env => request(client, env.Token)), refusal);

    internal IO<Seq<T>> Pages<T>(string subject, Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list)
        => Send(subject, (s3, token) => list(s3.Paginators).ToArrayAsync(token).AsTask()).Map(static rows => toSeq(rows));

    internal IO<Seq<TResult>> Bounded<TItem, TResult>(Seq<TItem> items, Func<TItem, IO<TResult>> step)
        => items.Count switch {
            0 => IO.pure(Seq<TResult>()),
            1 => step(items[0]).Map<Seq<TResult>>(static result => [result]),
            _ => IO.liftAsync(async env => {
                TResult[] results = new TResult[items.Count];
                await Parallel.ForEachAsync(
                    items.AsEnumerable().Index(),
                    new ParallelOptions { MaxDegreeOfParallelism = config.ConcurrentServiceRequests, CancellationToken = env.Token },
                    async (row, token) => results[row.Index] = await step(row.Item).RunAsync(token).ConfigureAwait(false)).ConfigureAwait(false);
                return toSeq(results);
            }),
        };

    // --- [FAILURES]

    internal static IO<Option<T>> Found<T>(IO<T> sent) => sent.Map(static held => Some(held)) | @catch(DataReason.NotFound.IsCauseOf, static _ => IO.pure(Option<T>.None));

    internal static IO<T> Answered<T>(object subject, IO<T> effect, Option<DataReason> refusal = default)
        => effect.MapFail(error => error.Exception
            .Bind(thrown => Reason(thrown, refusal.IfNone(DataReason.PreconditionFailed)))
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));

    internal static ErrorException? Translate(string key, Exception thrown)
        => Reason(thrown, DataReason.PreconditionFailed)
            .Map(reason => Fault.Of(reason, key, inner: Error.New(thrown)).ToErrorException())
            .ValueUnsafe();

    private static Option<DataReason> CodeReason(string? code, DataReason refusal)
        => code switch {
            "RequestTimeout" or "RequestTimeTooSkewed" => DataReason.Unavailable,
            "SlowDown" => DataReason.Throttled,
            "BadDigest" or "InvalidDigest" or "XAmzContentSHA256Mismatch" or "InvalidPart" or "InvalidPartOrder" => DataReason.Corrupt,
            "NoSuchBucket" => DataReason.Invalid,
            "NoSuchKey" or "NoSuchUpload" => DataReason.NotFound,
            "ConditionalRequestConflict" or "PreconditionFailed" => refusal,
            "ExpiredToken" or "InvalidToken" or "AccessDenied" => DataReason.AccessDenied,
            "NotImplemented" => DataReason.Unsupported,
            _ => None,
        };

    private static Option<DataReason> Reason(Exception thrown, DataReason refusal)
        => thrown switch {
            OperationCanceledException => None,
            AmazonUnmarshallingException => DataReason.Unreadable,
            AmazonServiceException service => CodeReason(service.ErrorCode, refusal) || service.StatusCode switch {
                HttpStatusCode.TooManyRequests => DataReason.Throttled,
                HttpStatusCode.NotFound => DataReason.NotFound,
                HttpStatusCode.PreconditionFailed => refusal,
                HttpStatusCode.RequestedRangeNotSatisfiable => DataReason.RangeNotSatisfiable,
                HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => DataReason.AccessDenied,
                HttpStatusCode.NotImplemented => DataReason.Unsupported,
                HttpStatusCode.Conflict or >= HttpStatusCode.InternalServerError => DataReason.Unavailable,
                _ => DataReason.Invalid,
            },
            FileNotFoundException or DirectoryNotFoundException => DataReason.NotFound,
            UnauthorizedAccessException => DataReason.AccessDenied,
            AmazonClientException or HttpRequestException or IOException or TimeoutException => DataReason.Unavailable,
            { InnerException: { } cause } => Reason(cause, refusal),
            _ => None,
        };

    // --- [OBJECTS]

    internal IO<Option<ObjectMetadata>> Head(string key)
        => Head(key, response => ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata));

    private IO<Option<T>> Head<T>(string key, Func<GetObjectMetadataResponse, Fin<T>> read)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Name, Key = key }, token))
            .Bind(response => IO.lift(read(response))));

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read)
        => Found((read switch {
            BlobRead.Full or BlobRead.Verified =>
                from response in use(Send(key, (_, token) => _transfers.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                    BucketName = Name,
                    Key = key,
                    MultipartDownloadType = MultipartDownloadType.RANGE,
                    PartSize = PartSize,
                    MaxInMemoryParts = config.ConcurrentServiceRequests,
                }, token)))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response.ResponseStream, key)),
            BlobRead.Range { Offset: var offset, Length: var length } =>
                from response in use(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                    BucketName = Name,
                    Key = key,
                    ByteRange = length
                        .Filter(count => count - 1 <= long.MaxValue - offset)
                        .Map(count => new ByteRange(offset, offset + (count - 1)))
                        .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-"))),
                }, token)))
                from total in IO.lift((ContentRangeHeaderValue.TryParse(response.ContentRange, out ContentRangeHeaderValue? range) ? Optional(range.Length) : None)
                    .ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(response.ContentRange)))))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, total, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response.ResponseStream, key)),
        })
            .Bind(opened => Verified(key, read, opened.Metadata, opened.Content))
            .BracketFail());

    private static IO<(ObjectMetadata Metadata, Stream Content)> Verified(string key, BlobRead read, ObjectMetadata metadata, Stream content)
        => IO.lift(Fin<(ObjectMetadata Metadata, Stream Content)> () => read switch {
            BlobRead.Full or BlobRead.Range => (metadata, content),
            BlobRead.Verified => metadata.Blob.Digest
                .ToFin(Fault.Of(DataReason.Unreadable, key))
                .Map(digest => (Metadata: metadata, Content: (Stream)new DigestStream(content, digest.Kind, expected: digest))),
        });

    internal IO<Seq<BlobMeta>> Listed(Page page)
        => Pages(page.Prefix.IfNone(Name), pages => page.Limit.Fold<IAsyncEnumerable<S3Object>>(
                pages
                    .ListObjectsV2(new ListObjectsV2Request {
                        BucketName = Name,
                        Prefix = page.Prefix.ValueUnsafe(),
                        StartAfter = page.After.ValueUnsafe(),
                        MaxKeys = page.Limit.Map(static count => int.Min(count, 1_000)).ToNullable(),
                    })
                    .S3Objects,
                static (objects, count) => objects.Take(count)))
            .Bind(static found => IO.lift(found.Traverse(Describe).As()));

    private static Fin<BlobMeta> Describe(S3Object held) => ObjectMetadata.Listed(held.Key, held.ETag, held.LastModified, held.Size);

    internal IO<Option<Revision>> Tested(string key, Option<Precondition> when)
        => from held in Head(key, response => ObjectMetadata.Tag(key, response.ETag))
           from valid in IO.lift(when.Traverse(stated => stated.Met(held, key)).As())
           select held;

    internal IO<bool> Delete(string key, Option<Precondition> condition)
        => from allowed in condition.IsNone ? IO.pure(unit) : Conditions(key).Bind(static supported => IO.lift(supported.Delete))
           from found in Tested(key, condition)
           from deleted in found.Traverse(_ => Remove(key, condition)).As()
           select deleted.IfNone(noneValue: false);

    internal IO<bool> Remove(string key, Option<Precondition> condition)
        => Found(Send(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest { BucketName = Name, Key = key, IfMatch = condition.IfMatch }, token), condition.Refusal))
            .Map(static found => found.IsSome);

    internal IO<Unit> RemoveAll(Seq<string> keys)
        => toSeq(keys.Distinct().Chunk(1_000))
            .Map<K<IO, Unit>>(Removed)
            .PartitionFallible()
            .As()
            .Bind(static result => result.Fails.IsEmpty ? IO.pure(unit) : IO.fail<Unit>(Error.Many(result.Fails)));

    private IO<Unit> Removed(string[] batch)
        => Answered(Name, IO.liftAsync(env => client.DeleteObjectsAsync(new DeleteObjectsRequest {
            BucketName = Name,
            Objects = [.. batch.Select(static key => new KeyVersion { Key = key })],
            Quiet = true,
        }, env.Token))
            .IfFail(Partial))
            .Bind(response => toSeq(response.DeleteErrors ?? []).Choose(Refused) switch {
                { IsEmpty: true } => IO.pure(unit),
                var failures => IO.fail<Unit>(Error.Many(failures)),
            });

    private static IO<DeleteObjectsResponse> Partial(Error error)
        => error.Exception.Match(
            Some: thrown => thrown is DeleteObjectsException { Response: { DeleteErrors.Count: > 0 } response }
                ? IO.pure(response)
                : IO.fail<DeleteObjectsResponse>(error),
            None: () => IO.fail<DeleteObjectsResponse>(error));

    private Option<Error> Refused(DeleteError failure) {
        DataReason reason = CodeReason(failure.Code, DataReason.PreconditionFailed).IfNone(DataReason.Unavailable);
        return reason == DataReason.NotFound
            ? None
            : Some<Error>(Fault.Of(reason, failure.Key ?? Name, inner: Optional(failure.Message).Map(static message => Error.New(message))));
    }

    // --- [DIGESTS]

    internal IO<ObjectMetadata> Digested(ObjectMetadata held, DigestKind kind)
        => held.Digests.ContainsKey(kind)
            ? IO.pure(held)
            : (from found in Read(held.Blob.Key, new BlobRead.Full())
               from opened in IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, held.Blob.Key)))
               from content in useAsync(IO.pure(opened.Content))
               from same in IO.lift(Fault.Unless(opened.Metadata.Blob.Revision == held.Blob.Revision, DataReason.Corrupt, held.Blob.Key))
               from digest in Digest(content, kind, held.Blob.ByteCount)
               select held with { Digests = held.Digests.Add(kind, digest) }).Bracket();

    internal static IO<ContentDigest> Digest(Stream content, DigestKind kind, long length)
        => (from hashing in useAsync(() => new DigestStream(content, kind))
            from copied in IO.liftAsync(env => hashing.CopyToAsync(Stream.Null, env.Token).ToUnit())
            from complete in IO.lift(Fault.Unless(hashing.Position == length, DataReason.Corrupt, (Expected: length, Actual: hashing.Position)))
            select hashing.Digest).Bracket();

    // --- [UPLOADS]

    internal IO<Seq<MultipartUpload>> Uploads(Option<string> prefix)
        => Pages(prefix.IfNone(Name), pages => pages.ListMultipartUploads(new ListMultipartUploadsRequest { BucketName = Name, Prefix = prefix.ValueUnsafe() }).Uploads);

    internal IO<Unit> Abort(string key, string uploadId)
        => Found(Send(uploadId, (s3, token) => s3.AbortMultipartUploadAsync(new AbortMultipartUploadRequest { BucketName = Name, Key = key, UploadId = uploadId }, token)))
            .Map(static _ => unit);

    // --- [PROBES]

    internal IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)> Conditions(string key)
        => address.Conditions switch {
            S3Conditions.Assumed => IO.pure<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)>((unit, unit, unit)),
            S3Conditions.Verified => _probed.ValueIO.Bind(found => found.Match(Some: static result => IO.pure(result), None: () => Locked(key))),
        };

    private IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)> Locked(string key)
        => use(IO.liftAsync(env => _probeGate.WaitAsync(env.Token).ToUnit()), _ => IO.lift(() => ignore(_probeGate.Release())).Uninterrupted)
            .Bind(_ => _probed.Value.Match(Some: static held => IO.pure(held), None: () => Probe(key)))
            .Bracket();

    private IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)> Probe(string key) {
        string directory = key[..(key.AsSpan().LastIndexOf('/') + 1)];
        string name = $"probe-{Guid.CreateVersion7():N}";
        string probe = S3Interpreter.Key(directory + name).IfFail(name);
        S3Upload create = new(this, probe, UploadBody.Of(ReadOnlyMemory<byte>.Empty), new BlobHeaders(), HashMap<DigestKind, ContentDigest>(), WriteConditions.Absent);
        return (
            from stale in IO.lift(Revision.From("\"0\"").Map<Precondition>(static revision => new Precondition.Matching(revision)))
            let replace = create with { When = Some(stale) }
            from cleanup in use(IO.pure(probe), held => Remove(held, None).Map(static _ => unit).IfFail(unit).Uninterrupted)
            let fallback = (create with { When = None }).Whole().Map(static _ => false)
            from ready in create.Whole().Map(static _ => true) | @catch(DataReason.Unsupported.IsCauseOf, _ => fallback)
            from absent in ready ? Refused(create.Whole(), DataReason.Taken) : IO.pure(value: false)
            from matching in Refused(replace.Whole(), DataReason.Conflict)
            from deletion in Refused(Remove(probe, Some(stale)), DataReason.Conflict)
            let results = (
                Create: Fault.Unless(absent, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfNoneMatch))),
                Replace: Fault.Unless(matching, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfMatch))),
                Delete: Fault.Unless(deletion, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Delete, Header: nameof(DeleteObjectRequest.IfMatch))))
            from cached in _probed.SwapIO(_ => Some(results))
            select results).Bracket();
    }

    private static IO<bool> Refused<T>(IO<T> request, DataReason expected)
        => request.Map(static _ => false)
            | @catch(expected.IsCauseOf, static _ => IO.pure(value: true))
            | @catch(DataReason.Unsupported.IsCauseOf, static _ => IO.pure(value: false));
}

file sealed class ObjectStream(Stream content, string key) : Stream {
    private int _disposed;

    public override bool CanRead => content.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) {
        try {
            return content.Read(buffer);
        } catch (AmazonClientException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (HttpRequestException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (IOException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (AggregateException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        try {
            return await content.ReadAsync(buffer, cancellationToken).ConfigureAwait(false);
        } catch (AmazonClientException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (HttpRequestException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (IOException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        } catch (AggregateException thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return ValueTask.CompletedTask;

        GC.SuppressFinalize(this);
        return content.DisposeAsync();
    }

    protected override void Dispose(bool disposing) {
        if (disposing && Interlocked.Exchange(ref _disposed, 1) is 0)
            content.Dispose();

        base.Dispose(disposing);
    }
}
