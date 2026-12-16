using System.Buffers;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum Mutation {
    Named,
    ContentAddressed,
    Delete,
    Commit,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class S3Interpreter(IO<Instant> now, S3Address address, Protocol protocol, AmazonS3Client client, TransferUtilityConfig config) : StoreInterpreter(now) {

    // --- [CLIENT]

    private readonly AmazonS3Client _client = client;
    private readonly TransferUtility _transfers = new(client, config);
    private readonly int _width = config.ConcurrentServiceRequests;

    internal string Bucket { get; } = address.Bucket;

    internal long PartSize { get; } = config.MinSizeBeforePartUpload;

    internal Option<ChecksumAlgorithm> Algorithm { get; } = address.Checksum switch {
        RequestChecksumCalculation.WHEN_REQUIRED => None,
        RequestChecksumCalculation.WHEN_SUPPORTED => ChecksumAlgorithm.CRC64NVME,
    };

    public override ValueTask DisposeAsync() {
        _transfers.Dispose();
        _client.Dispose();
        return base.DisposeAsync();
    }

    internal IO<TResponse> Send<TResponse>(Func<AmazonS3Client, CancellationToken, Task<TResponse>> request, string subject, Option<Precondition> when = default)
        => Answered(IO.liftAsync(env => request(_client, env.Token)), subject, when);

    internal IO<Seq<T>> Pages<T>(Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list, string subject)
        => Send((s3, token) => list(s3.Paginators).ToArrayAsync(token).AsTask(), subject).Map(static rows => toSeq(rows));

    internal IO<Seq<TResult>> Bounded<TItem, TResult>(Seq<TItem> items, Func<TItem, IO<TResult>> step)
        => toSeq(items.Chunk(_width)).MapM(IO<Seq<TResult>> (TItem[] chunk) => toSeq(chunk).Traverse(step).As()).Map(static waves => waves.Flatten());

    // --- [SCOPE]

    protected override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.Batch => unit,
            Scope.ReadTransaction or Scope.WriteTransaction => base.Accepts(scope),
        };

    internal static Fin<IO<IO<T>>> Plan<T>(Fin<IO<T>> plan) => plan.Map(static effect => effect.Map(static value => IO.pure(value)));

    internal static Fin<string> Key(string key) => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(key) <= 1024, DataReason.Invalid, key).Map(_ => key);

    internal static Fin<Unit> Accepts(Mutation mutation, Option<Precondition> when)
        => when
            .Map(Fin<Unit> (held) => (mutation, held) switch {
                (Mutation.ContentAddressed, Precondition.Absent or Precondition.Exists or Precondition.Matching or Precondition.AtVersion)
                    or (Mutation.Delete, Precondition.Absent)
                    or (Mutation.Commit, Precondition.Matching) => Fault.Of(DataReason.Invalid, (Mutation: mutation, When: held)),
                (Mutation.Named or Mutation.Delete or Mutation.Commit, Precondition.Exists or Precondition.AtVersion)
                    => Fault.Of(DataReason.Unsupported, (Mutation: mutation, When: held)),
                (Mutation.Named or Mutation.Commit, Precondition.Absent) or (Mutation.Named or Mutation.Delete, Precondition.Matching) => unit,
            })
            .IfNone(unit);

    internal static (string? IfMatch, string? IfNoneMatch) Conditions(Option<Precondition> when)
        => when.Match<(string? IfMatch, string? IfNoneMatch)>(
            Some: static held => held switch {
                Precondition.Absent => (null, "*"),
                Precondition.Matching { Revision: var revision } => (revision.To(), null),
                Precondition.Exists or Precondition.AtVersion => (null, null),
            },
            None: static () => (null, null));

    // --- [HOOKS]

    protected override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Plan(Key(key).Map(valid => Head(valid).Map(static found => found.Map(static held => held.Meta))));

    protected override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read) => Plan(Key(key).Map(valid => Read(valid, read)));

    protected override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Plan(S3Upload.Write(this, target, source, headers, when));

    protected override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => Plan((Key(key), Accepts(Mutation.Delete, when)).Apply((valid, _) => Delete(valid, when)).As());

    protected override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit)
        => Plan(Fault.Unless(limit.ForAll(static count => count > 0), DataReason.Invalid, (Prefix: prefix, Limit: limit))
            .Map(_ => Keys(prefix, limit).Bind(keys => Bounded(keys, Head)).Map(static found => found.Somes().Map(static held => held.Meta))));

    protected override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Plan((Key(key), Fault.Unless(expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7), DataReason.Invalid, (Key: key, Expiry: expiry)))
            .Apply((valid, _) => Now
                .Bind(at => Send(
                    (s3, _) => s3.GetPreSignedURLAsync(new GetPreSignedUrlRequest {
                        BucketName = Bucket,
                        Key = valid,
                        Verb = method switch {
                            PresignMethod.Get => HttpVerb.GET,
                            PresignMethod.Put => HttpVerb.PUT,
                        },
                        Expires = (at + expiry).ToDateTimeUtc(),
                        Protocol = protocol,
                    }),
                    valid))
                .Map(static signed => new Uri(signed)))
            .As());

    // --- [STAGES]

    private static readonly StoreCodec<StageManifest> s_manifest = StoreCodec.Json<StageManifest>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
    private static readonly Seq<Type> s_states = [typeof(StageState.Prepared), typeof(StageState.Sealed), typeof(StageState.Committed)];

    private sealed record Stage(Guid Id, string Prefix) {
        internal string Folder => $"{Prefix.TrimEnd('/')}/{Id:N}";

        internal Fin<Unit> Rooted
            => Fault.Unless(!string.IsNullOrWhiteSpace(Prefix), DataReason.Invalid, (StageId: Id, Prefix))
                .Bind(_ => Key(Marker(typeof(StageState.Committed))))
                .Map(static _ => unit);

        internal string Marker(Type state) => $"{Folder}.{JsonNamingPolicy.KebabCaseLower.ConvertName(state.Name)}.json";
    }

    protected override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Staged(stageId, prefix, stage => (
                stage.Rooted,
                Fault.Unless(
                    !entries.IsEmpty
                        && entries.Map(static entry => entry.RelativeName).Distinct().Count == entries.Count
                        && entries.Map(static entry => entry.DestinationKey).Distinct().Count == entries.Count,
                    DataReason.Invalid,
                    (StageId: stageId, Entries: entries)),
                entries
                    .Traverse(entry => (
                            Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName), DataReason.Invalid, (StageId: stageId, Entry: entry)),
                            Key($"{stage.Folder}/{entry.RelativeName}"),
                            Key(entry.DestinationKey))
                        .Apply((_, staged, destination) => new StageEntry(entry.RelativeName, staged, destination))
                        .As())
                    .As())
            .Apply(IO<StageManifest> (_, _, staged) => Current(stage).Bind(IO<StageManifest> (held) => held.Match(
                Some: found => IO.lift(Fault.Unless(found.State is StageState.Prepared && found.Entries == staged, DataReason.PreconditionFailed, stageId).Map(_ => found)),
                None: () => Stated(stage, new StageManifest(stageId, prefix, staged, new StageState.Prepared())))))
            .As());

    protected override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Staged(stageId, prefix, stage => stage.Rooted.Map(_ => Manifested(stage).Bind(IO<StageManifest> (manifest) => manifest.State switch {
            StageState.Prepared => Bounded(manifest.Entries, entry => Head(entry.StagedKey)
                    .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, entry.StagedKey))))
                    .Bind(held => Digests(entry.StagedKey, held.Digests)
                        .Bind(digests => IO.lift(digests.Find(digest).ToFin(Fault.Of(DataReason.Unreadable, (entry.StagedKey, Digest: digest)))))
                        .Map(stamped => new FileReceipt(entry.StagedKey, held.Meta.ByteCount, stamped, Revision: held.Meta.Revision))))
                .Bind(receipts => Stated(stage, manifest with { State = new StageState.Sealed(receipts) })),
            StageState.Sealed => IO.pure(manifest),
            StageState.Committed => IO.fail<StageManifest>(Fault.Of(DataReason.PreconditionFailed, stageId)),
        })));

    protected override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Staged(stageId, prefix, stage => (stage.Rooted, Accepts(Mutation.Commit, when))
            .Apply((_, _) => Manifested(stage).Bind(manifest => Committed(stage, manifest, when)))
            .As());

    protected override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix)
        => Staged(stageId, prefix, stage => stage.Rooted.Map(_ => Manifested(stage).Bind(manifest => Discarded(stage, manifest))));

    protected override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when)
        => Plan((Key(prefix), Accepts(Mutation.Commit, when))
            .Apply(IO<Seq<StageManifest>> (root, _) => Pages(
                    pages => pages.ListObjectsV2(new ListObjectsV2Request { BucketName = Bucket, Prefix = $"{root.TrimEnd('/')}/", Delimiter = "/" }).Responses,
                    root)
                .Map(static responses => toHashSet(responses
                    .Bind(static response => toSeq(response.CommonPrefixes ?? []) + toSeq(response.S3Objects ?? []).Map(static held => held.Key))))
                .Bind(IO<Seq<Option<StageManifest>>> (listed) => toSeq(toSeq(listed)
                        .Choose(name => Guid.TryParseExact(name[(root.TrimEnd('/').Length + 1)..].Split('/', '.')[0], "N", out Guid stageId) ? Some(stageId) : None)
                        .Distinct()
                        .Order())
                    .Map(stageId => new Stage(stageId, prefix))
                    .MapM(IO<Option<StageManifest>> (Stage stage) => Latest(stage, listed).Bind(IO<Option<StageManifest>> (found) => found.Match(
                        Some: manifest => manifest.State switch {
                            StageState.Prepared => Discarded(stage, manifest).Map(static Option<StageManifest> (Unit _) => None),
                            StageState.Sealed or StageState.Committed => Committed(stage, manifest, when).Map(Some),
                        },
                        None: () => Cleared(stage).Map(static Option<StageManifest> (Unit _) => None)))))
                .Map(static recovered => recovered.Somes()))
            .As());

    private static Fin<IO<IO<T>>> Staged<T>(Guid stageId, string prefix, Func<Stage, Fin<IO<T>>> transition) => Plan(transition(new Stage(stageId, prefix)));

    private IO<Option<StageManifest>> Current(Stage stage) => Keys($"{stage.Folder}.", None).Bind(keys => Latest(stage, toHashSet(keys)));

    private IO<StageManifest> Manifested(Stage stage) => Current(stage).Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, stage.Id))));

    private IO<Option<StageManifest>> Latest(Stage stage, HashSet<string> listed)
        => s_states.Rev().Map(stage.Marker).Find(listed.Contains).Traverse(Marked).As().Map(static found => found.Flatten());

    private IO<Option<StageManifest>> Marked(string marker)
        => Read(marker, new BlobRead.Full()).Bind(found => found
            .Traverse(opened => (
                from content in use(() => opened.Content)
                from owner in use(() => MemoryOwner<byte>.Allocate((int)opened.Meta.ByteCount))
                from filled in IO.liftAsync(env => content.ReadExactlyAsync(owner.Memory, env.Token).AsTask().ToUnit())
                from manifest in IO.lift(s_manifest.Decode(new EncodedBytes(CodecKind.Json, owner.Memory)))
                select manifest).Bracket())
            .As());

    private IO<StageManifest> Stated(Stage stage, StageManifest manifest)
        => IO.lift(s_manifest.Encode(manifest))
            .Bind(encoded => IO.lift(S3Upload.Write(
                this,
                new BlobTarget.Named(stage.Marker(manifest.State.GetType())),
                new BlobSource.Bytes(encoded.Bytes),
                new BlobHeaders(MediaTypeNames.Application.Json),
                new Precondition.Absent())))
            .Flatten()
            .Map(_ => manifest)
            | @catch(
                static error => Reasoned(error, DataReason.Taken),
                _ => Marked(stage.Marker(manifest.State.GetType())).Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, stage.Id)))));

    private IO<Unit> Cleared(Stage stage) => Keys($"{stage.Folder}/", None).Bind(keys => Bounded(keys, key => Delete(key, None))).Map(static _ => unit);

    private IO<Unit> Discarded(Stage stage, StageManifest manifest)
        => manifest.State switch {
            StageState.Prepared or StageState.Sealed => Delete(stage.Marker(typeof(StageState.Sealed)), None)
                .Bind(_ => Cleared(stage))
                .Bind(_ => Delete(stage.Marker(typeof(StageState.Prepared)), None))
                .Map(static _ => unit),
            StageState.Committed => IO.fail<Unit>(Fault.Of(DataReason.PreconditionFailed, stage.Id)),
        };

    private IO<StageManifest> Committed(Stage stage, StageManifest manifest, Option<Precondition> when)
        => from pending in IO.lift(manifest.State switch {
            StageState.Sealed { Receipts: var held } => Fin.Succ(manifest.Entries.Zip(held, static (entry, receipt) => receipt with { Key = entry.DestinationKey })),
            StageState.Committed { Receipts: var held } => held,
            StageState.Prepared => Fault.Of(DataReason.PreconditionFailed, stage.Id),
        })
           from marked in manifest.State switch {
               StageState.Sealed => unless(
                       when.IsNone,
                       Bounded(pending, receipt => Head(receipt.Key).Map(found => Published(receipt, found, when)))
                           .Bind(static checks => IO.lift(checks.Traverse(static check => check).As()))
                           .Map(static _ => unit))
                   .As()
                   .Bind(_ => Stated(stage, manifest with { State = new StageState.Committed(pending) }))
                   .Map(static _ => unit),
               StageState.Prepared or StageState.Committed => IO.pure(unit),
           }
           from receipts in Bounded(manifest.Entries.Zip(pending), row => Copied(row.First, row.Second, when))
           from cleaned in Cleared(stage).Bind(_ => s_states.Map(stage.Marker).MapM(marker => Delete(marker, None)))
           select manifest with { State = new StageState.Committed(receipts) };

    private IO<FileReceipt> Copied(StageEntry entry, FileReceipt receipt, Option<Precondition> when)
        => from heads in (Head(receipt.Key), Head(entry.StagedKey)).Apply(static (destination, staged) => (Destination: destination, Staged: staged)).As()
           from published in IO.lift(Published(receipt, heads.Destination, when))
           from revision in published.Match(
               Some: static held => IO.pure(held),
               None: () => IO
                   .lift(heads.Staged.Filter(held => Some(held.Meta.Revision) == receipt.Revision).ToFin(Fault.Of(DataReason.Corrupt, entry.StagedKey)))
                   .Bind(held => new S3Upload(this, receipt.Key, new UploadBody.Stored(held.Meta), held.Meta.Headers, held.Digests, when).Send(None))
                   | @catch(
                       static error => Reasoned(error, DataReason.Taken, DataReason.PreconditionFailed),
                       _ => Head(receipt.Key)
                           .Bind(again => IO.lift(Published(receipt, again, when)))
                           .Bind(raced => IO.lift(raced.ToFin(Fault.Of(DataReason.Corrupt, entry.StagedKey))))))
           select receipt with { Revision = revision };

    private static Fin<Option<Revision>> Published(FileReceipt receipt, Option<(BlobMeta Meta, HashMap<DigestKind, ContentDigest> Digests)> destination, Option<Precondition> when)
        => destination.Filter(held => held.Digests.Find(receipt.Digest.Kind) == Some(receipt.Digest)).Map(static held => held.Meta.Revision) switch {
            { IsSome: true } published => published,
            _ => Fault.Unless(destination.IsNone || when.IsNone, DataReason.Taken, receipt.Key).Map(static _ => Option<Revision>.None),
        };

    // --- [OBJECTS]

    internal IO<Option<(BlobMeta Meta, HashMap<DigestKind, ContentDigest> Digests)>> Head(string key)
        => Found(Send((s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Bucket, Key = key }, token), key))
            .Bind(found => IO.lift(found
                .Traverse(response => Meta(key, response.ETag, response.LastModified, response.ContentRange, response.Headers, response.Metadata))
                .As()));

    internal IO<Option<(BlobMeta Meta, Stream Content)>> Read(string key, BlobRead read)
        => Found(read switch {
            BlobRead.Full or BlobRead.Verified => Send(
                    (_, token) => _transfers.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                        BucketName = Bucket,
                        Key = key,
                        MultipartDownloadType = MultipartDownloadType.RANGE,
                        PartSize = PartSize,
                        MaxInMemoryParts = _width,
                        ChecksumMode = Algorithm.Map(static _ => ChecksumMode.ENABLED).ValueUnsafe(),
                    }, token),
                    key)
                .Map(response => (
                    Described: Meta(key, response.ETag, response.LastModified, response.ContentRange, response.Headers, response.Metadata),
                    Content: response.ResponseStream)),
            BlobRead.Range { Offset: var offset, Length: var length } => Send(
                    (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                        BucketName = Bucket,
                        Key = key,
                        ByteRange = length
                            .Map(count => new ByteRange(offset, offset + count - 1))
                            .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-"))),
                    }, token),
                    key)
                .Map(response => (
                    Described: Meta(key, response.ETag, response.LastModified, response.ContentRange, response.Headers, response.Metadata),
                    Content: response.ResponseStream)),
        })
            .Bind(found => found
                .Traverse(opened => IO.lift(
                        from held in opened.Described
                        from content in (read switch {
                            BlobRead.Full or BlobRead.Range => Some(opened.Content),
                            BlobRead.Verified => held.Meta.Digest.Map<Stream>(digest => new DigestStream(opened.Content, digest.Kind, expected: digest)),
                        }).ToFin(Fault.Of(DataReason.Unreadable, key))
                        select (held.Meta, Content: content))
                    .IfFail(error => IO.lift(opened.Content.Dispose).Bind(_ => IO.fail<(BlobMeta Meta, Stream Content)>(error))))
                .As());

    internal IO<bool> Delete(string key, Option<Precondition> when)
        => from found in Head(key)
           let expected = Conditions(when).IfMatch
           from tested in IO.lift(Fault.Unless(
               found.ForAll(held => expected is null || string.Equals(expected, held.Meta.Revision.To(), StringComparison.Ordinal)),
               DataReason.Conflict,
               key))
           from deleted in found
               .Traverse(_ => Send((s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest { BucketName = Bucket, Key = key, IfMatch = expected }, token), key, when))
               .As()
           select found.IsSome;

    internal IO<Seq<string>> Keys(Option<string> prefix, Option<int> limit)
        => Pages(
            pages => limit.Fold(
                pages
                    .ListObjectsV2(new ListObjectsV2Request {
                        BucketName = Bucket,
                        Prefix = prefix.ValueUnsafe(),
                        MaxKeys = limit.Filter(static count => count < 1_000).ToNullable(),
                    })
                    .S3Objects
                    .Select(static held => held.Key),
                static (keys, count) => keys.Take(count)),
            prefix.IfNone(Bucket));

    internal IO<HashMap<DigestKind, ContentDigest>> Digests(string key, HashMap<DigestKind, ContentDigest> held)
        => toSeq(DigestKind.Items).Filter(kind => !held.ContainsKey(kind)) switch {
            { IsEmpty: true } => IO.pure(held),
            var lacking => Read(key, new BlobRead.Full())
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                .Bind(opened => Digests(opened.Content, lacking))
                .Map(read => held + read)
                .Bracket(),
        };

    internal static IO<HashMap<DigestKind, ContentDigest>> Digests(Stream content, Seq<DigestKind> kinds)
        => from layers in IO.lift(() => kinds.Fold(
               Seq<DigestStream>(),
               (held, kind) => held.Add(new DigestStream(held.Last.Map<Stream>(static layer => layer).IfNone(content), kind))))
           from outer in use(() => layers.Last.Map<Stream>(static layer => layer).IfNone(content))
           from copied in IO.liftAsync(env => outer.CopyToAsync(Stream.Null, env.Token).ToUnit())
           select toHashMap(layers.Map(static layer => layer.Digest).Map(static digest => (digest.Kind, digest)));

    // --- [METADATA]

    internal const string DigestPrefix = "digest-";

    internal static string MetadataName(DigestKind kind) => DigestPrefix + kind.Key;

    internal static Fin<Revision> Etag(string key, string? etag)
        => Optional(etag).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(Revision)))).Bind(Revision.From);

    private static Fin<(BlobMeta Meta, HashMap<DigestKind, ContentDigest> Digests)> Meta(string key, string? etag, DateTime? modified, string? range, HeadersCollection headers,
        MetadataCollection metadata)
        => (Etag(key, etag),
                Optional(modified).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.UpdatedAt)))),
                (Optional(range).Bind(static stated => ContentRangeHeaderValue.TryParse(stated, out ContentRangeHeaderValue? parsed) ? Optional(parsed.Length) : None)
                    || Some(headers.ContentLength).Filter(static length => length >= 0))
                    .ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.ByteCount)))),
                toSeq(DigestKind.Items)
                    .Choose(kind => Optional(metadata[MetadataName(kind)]).Map(hex => (Kind: kind, Hex: hex)))
                    .Traverse(entry => new byte[entry.Hex.Length / 2] is var bytes && Convert.FromHexString(entry.Hex, bytes, out _, out _) is OperationStatus.Done
                        ? ContentDigest.From(entry.Kind, bytes)
                        : Fault.Of(DataReason.Corrupt, (Key: key, entry.Kind, entry.Hex)))
                    .As())
            .Apply((revision, at, bytes, digests) => (
                Meta: new BlobMeta(
                    key,
                    bytes,
                    digests.Find(digest => key.EndsWith(digest.Hex, StringComparison.Ordinal)) || digests.Head,
                    revision,
                    at.ToUniversalTime().ToInstant(),
                    new BlobHeaders(
                        Optional(headers.ContentType),
                        Optional(headers.ContentEncoding),
                        toMap(toSeq(metadata.Keys)
                            .Map(name => (Name: name["x-amz-meta-".Length..].ToLowerInvariant(), Value: metadata[name]))
                            .Filter(static entry => !entry.Name.StartsWith(DigestPrefix, StringComparison.Ordinal))))),
                Digests: toHashMap(digests.Map(static digest => (digest.Kind, digest)))))
            .As();

    // --- [FAILURES]

    internal static bool Reasoned(Error error, params Seq<DataReason> reasons)
        => error.Filter<Fault<DataReason>>().Head is Fault<DataReason> { Reason: var reason } && reason.Exists(held => reasons.Exists(expected => expected == held));

    internal static IO<Option<T>> Found<T>(IO<T> sent)
        => sent.Map(static held => Some(held)) | @catch(static error => Reasoned(error, DataReason.NotFound), static _ => IO.pure(Option<T>.None));

    internal static IO<T> Answered<T>(IO<T> effect, string subject, Option<Precondition> when = default)
        => effect.MapFail(error => error.Exception
            .Bind(thrown => thrown switch {
                AmazonUnmarshallingException => Some(DataReason.Unreadable),
                AmazonServiceException { StatusCode: var status, ErrorCode: var code } => Some((status, code) switch {
                    (HttpStatusCode.NotFound, _) => DataReason.NotFound,
                    (HttpStatusCode.PreconditionFailed, _) => when
                        .Map(static held => held switch {
                            Precondition.Absent => DataReason.Taken,
                            Precondition.Matching => DataReason.Conflict,
                            Precondition.Exists or Precondition.AtVersion => DataReason.PreconditionFailed,
                        })
                        .IfNone(DataReason.PreconditionFailed),
                    (HttpStatusCode.Conflict, _) => DataReason.Unavailable,
                    (HttpStatusCode.RequestedRangeNotSatisfiable, _) => DataReason.RangeNotSatisfiable,
                    (HttpStatusCode.Forbidden, "RequestTimeTooSkewed") => DataReason.Unavailable,
                    (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => DataReason.AccessDenied,
                    (HttpStatusCode.TooManyRequests, _) or (HttpStatusCode.ServiceUnavailable, "SlowDown") => DataReason.Throttled,
                    (HttpStatusCode.NotImplemented, _) => DataReason.Unsupported,
                    (HttpStatusCode.BadRequest, "BadDigest" or "InvalidDigest" or "XAmzContentSHA256Mismatch" or "InvalidPart" or "InvalidPartOrder") => DataReason.Corrupt,
                    (HttpStatusCode.BadRequest, "RequestTimeout") or ( >= HttpStatusCode.InternalServerError, _) => DataReason.Unavailable,
                    _ => DataReason.Invalid,
                }),
                FileNotFoundException or DirectoryNotFoundException => Some(DataReason.NotFound),
                UnauthorizedAccessException => Some(DataReason.AccessDenied),
                AmazonClientException or HttpRequestException or IOException => Some(DataReason.Unavailable),
                _ => Option<DataReason>.None,
            })
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));
}
