using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Amazon.Runtime;
using Amazon.Runtime.Internal;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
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

internal sealed record UploadAttemptKey(string StorageKey, ContentDigest Digest, BlobHeaders Headers, string SourceIdentity);

internal sealed record OwnedUpload(string UploadId, Option<ChecksumType> ChecksumType);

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
                StorageReason.Invalid,
                headers)
            .Map(_ => headers with { Metadata = toMap(fields.Map(static item => (item.Field, item.Value))) });
    }

    internal static Fin<Revision> Tag(string key, string? etag) => Optional(etag).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(Revision)))).Bind(Revision.From);

    internal static Fin<BlobMeta> Listed(string key, string? etag, DateTime? modified, long? byteCount)
        => (Tag(key, etag),
                Optional(modified).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.UpdatedAt)))),
                Optional(byteCount).Filter(static count => count >= 0).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.ByteCount)))))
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
            : Fault.Of(StorageReason.Corrupt, (Key: key, Kind: kind, Text: text));
}

// --- [SERVICES] ------------------------------------------------------------------------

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
        Seq<(int Id, string Key, Revision Revision)> items = pending.ConditionalItems;
        if (items.IsEmpty)
            return IO.pure(unit);

        IO<Seq<(int Id, Option<Error> Failure)>> executed = Objects.Conditions.BatchDelete.IsSucc
            ? DistinctRounds(items).FoldM(
                Seq<(int Id, Option<Error> Failure)>(),
                (acc, round) => Objects.Bounded(toSeq(round.Chunk(1_000)).Strict(), Objects.RemoveConditionalBatch)
                    .Map(chunks => acc + chunks.Flatten()))
            : Objects.Bounded(
                items,
                item => Objects.Delete(item.Key, Some<Precondition>(new Precondition.Matching(item.Revision)))
                    .Map(static _ => Option<Error>.None)
                    .IfFail(static error => IO.pure(Some(error)))
                    .Map(failure => (item.Id, Failure: failure)));

        return executed.Bind(outcomes => pending.ConditionalOutcomes.SwapIO(_ => toHashMap(outcomes))).Map(static _ => unit);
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

    internal Fin<IO<IO<Option<T>>>> Read<T>(string key, Revision revision, BlobRead read, Func<BlobMeta, Stream, IO<T>> consume, Option<Scope> scope) {
        return Plan((Objects.ValidKey(key),
                Fault.Unless(scope.IsNone || scope.Exists(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: typeof(S3Address), Scope: scope)),
                Fault.Unless(read is not BlobRead.Range range || (range.Offset >= 0 && range.Length.ForAll(static count => count > 0)),
                    StorageReason.RangeNotSatisfiable, (key, read)),
                Objects.Conditions.PinnedRead)
            .Apply((valid, _, _, _) => Objects.Read(valid, read, Some(revision)).Bind(found => found.Traverse(Consume).As()))
            .As());

        IO<T> Consume((ObjectMetadata Metadata, Stream Content) opened)
            => IO.pure(opened.Content).Using(content =>
                from value in consume(opened.Metadata.Blob, content)
                from verified in when(read is BlobRead.Verified, Complete(content))
                select value);

        static IO<Unit> Complete(Stream content)
            => IO.token.Bind(token => IO.liftAsync(() => content.CopyToAsync(Stream.Null, token).ToUnit()))
                .Bind(_ => content is DigestStream digest ? IO.lift(digest.Complete()).Map(static _ => unit) : unitIO);
    }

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

internal sealed class Bucket(S3Address address, Protocol protocol, TransferUtilityConfig config, IAmazonS3 client, bool ownsClient, string namespacePrefix,
    IO<Instant> now) : IDisposable {
    private readonly TransferUtility? _downloads = address.ParallelDownloads ? new(client, config) : null;
    private readonly ConcurrentDictionary<UploadAttemptKey, OwnedUpload> _ownedUploads = new();

    internal (Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead) Conditions { get; private set; }

    internal Fin<Unit> StageConditions => (Conditions.Create, Conditions.Replace, Conditions.Delete).Apply(static (_, _, _) => unit).As();

    internal S3Profile Profile => address.Profile;

    internal int WriterSpillBytes => address.WriterSpillBytes;

    internal TimeSpan LeaseDuration => address.StageLeaseDuration;

    internal string Name => address.Bucket;

    internal string NamespacePrefix { get; } = namespacePrefix;

    internal Protocol Protocol { get; } = protocol;

    internal long PartSize => config.MinSizeBeforePartUpload;

    internal ChecksumAlgorithm? Algorithm
        => address.RequestChecksumCalculation switch {
            RequestChecksumCalculation.WHEN_SUPPORTED => ChecksumAlgorithm.CRC64NVME,
            RequestChecksumCalculation.WHEN_REQUIRED => null,
        };

    public void Dispose() {
        _downloads?.Dispose();
        if (ownsClient)
            client.Dispose();
    }

    // --- [NAMESPACE]

    internal string StorageKey(string publicKey) => NamespacePrefix.Length is 0 ? publicKey : NamespacePrefix + publicKey;

    internal string? StoragePrefix(Option<string> publicPrefix)
        => publicPrefix.Match(
            Some: prefix => NamespacePrefix + prefix,
            None: () => NamespacePrefix.Length is 0 ? null : NamespacePrefix);

    internal string? StorageCursor(Option<string> publicAfter) => publicAfter.Map(StorageKey).ValueUnsafe();

    internal Fin<string> PublicKey(string storageKey)
        => NamespacePrefix.Length is 0
            ? storageKey
            : storageKey.StartsWith(NamespacePrefix, StringComparison.Ordinal) && storageKey.Length > NamespacePrefix.Length
                ? storageKey[NamespacePrefix.Length..]
                : Fault.Of(StorageReason.Unreadable, (Prefix: NamespacePrefix, Key: storageKey));

    internal Fin<string> ValidKey(string key)
        => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(StorageKey(key)) <= 1024, StorageReason.Invalid, key).Map(_ => key);

    // --- [OWNED_UPLOADS]

    internal Option<OwnedUpload> FindOwnedUpload(UploadAttemptKey key) => _ownedUploads.TryGetValue(key, out OwnedUpload? held) ? Some(held) : None;

    internal void TrackOwnedUpload(UploadAttemptKey key, OwnedUpload upload) => _ownedUploads[key] = upload;

    internal void ForgetOwnedUpload(UploadAttemptKey key, OwnedUpload upload) => _ = _ownedUploads.TryRemove(new KeyValuePair<UploadAttemptKey, OwnedUpload>(key, upload));

    // --- [REQUESTS]

    internal IO<TResponse> Send<TResponse>(string subject, Func<IAmazonS3, CancellationToken, Task<TResponse>> request, Option<StorageReason> refusal = default)
        => Answered(subject, IO.liftAsync(env => request(client, env.Token)), refusal);

    internal IO<Seq<T>> Pages<T>(string subject, Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list)
        => Send(subject, (s3, token) => list(s3.Paginators).ToArrayAsync(token).AsTask()).Map(static rows => toSeq(rows));

    internal IO<Seq<string>> DirectChildren(string publicPrefix) {
        string storagePrefix = NamespacePrefix + publicPrefix;
        return Pages(publicPrefix, pages => pages.ListObjectsV2(new ListObjectsV2Request {
            BucketName = Name,
            Prefix = storagePrefix,
            Delimiter = "/",
        }).Responses)
            .Bind(responses => IO.lift(responses.Bind(static page => toSeq(page.CommonPrefixes ?? []) + toSeq(page.S3Objects ?? []).Map(static item => item.Key))
                .Traverse(PublicKey)
                .As()));
    }

    internal IO<Uri> Sign(string key, HttpVerb verb, Instant expires, Option<Action<GetPreSignedUrlRequest>> configure)
        => Send(key, (s3, token) => {
            token.ThrowIfCancellationRequested();
            GetPreSignedUrlRequest request = new() {
                BucketName = Name, Key = StorageKey(key), Verb = verb, Expires = expires.ToDateTimeUtc(), Protocol = Protocol,
            };
            configure.Iter(customize => customize(request));
            return s3.GetPreSignedURLAsync(request);
        }).Map(static url => new Uri(url, new UriCreationOptions { DangerousDisablePathAndQueryCanonicalization = true }));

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

    internal static IO<Option<T>> Found<T>(IO<T> sent) => sent.Map(static held => Some(held)) | @catch(StorageReason.NotFound.IsCauseOf, static _ => IO.pure(Option<T>.None));

    internal IO<T> Answered<T>(object subject, IO<T> effect, Option<StorageReason> refusal = default)
        => effect.IfFail(error => error.Exception
            .Bind(thrown => Reason(thrown, refusal.IfNone(StorageReason.PreconditionFailed))
                .Map(reason => (Reason: reason, Thrown: thrown)))
            .Match(
                Some: mapped => (mapped.Reason == StorageReason.Throttled || mapped.Reason == StorageReason.Unavailable
                        ? RetryAfterHeader(mapped.Thrown)
                        : Option<RetryConditionHeaderValue>.None)
                    .Match(
                        Some: parsed => parsed switch {
                            { Delta: { } delta } when delta > TimeSpan.Zero
                                => IO.fail<T>(mapped.Reason.WithRetryAfter(subject, NodaTime.Duration.FromTimeSpan(delta), inner: error)),
                            { Date: { } date } => now.Bind(at => Instant.FromDateTimeOffset(date) - at is var span && span > NodaTime.Duration.Zero
                                ? IO.fail<T>(mapped.Reason.WithRetryAfter(subject, span, inner: error))
                                : IO.fail<T>(Fault.Of(mapped.Reason, subject, inner: error))),
                            _ => IO.fail<T>(Fault.Of(mapped.Reason, subject, inner: error)),
                        },
                        None: () => IO.fail<T>(Fault.Of(mapped.Reason, subject, inner: error))),
                None: () => IO.fail<T>(error)));

    internal static ErrorException? Translate(string key, Exception thrown)
        => Reason(thrown, StorageReason.PreconditionFailed)
            .Map(reason => Fault.Of(reason, key, inner: Error.New(thrown)).ToErrorException())
            .ValueUnsafe();

    internal static bool IsHttp412(Error error)
        => error.Inner.Bind(static inner => inner.Exception)
            .Exists(static thrown => thrown is AmazonServiceException { StatusCode: HttpStatusCode.PreconditionFailed });

    private static Option<RetryConditionHeaderValue> RetryAfterHeader(Exception thrown)
        => thrown switch {
            HttpErrorResponseException { Response: { } response } when response.IsHeaderPresent("Retry-After")
                && RetryConditionHeaderValue.TryParse(response.GetHeaderValue("Retry-After"), out RetryConditionHeaderValue? parsed) => Some(parsed),
            { InnerException: { } inner } => RetryAfterHeader(inner),
            _ => None,
        };

    private static Option<StorageReason> CodeReason(string? code, StorageReason refusal)
        => code switch {
            "RequestTimeout" or "RequestTimeTooSkewed" or "OperationAborted" => StorageReason.Unavailable,
            "SlowDown" => StorageReason.Throttled,
            "BadDigest" or "InvalidDigest" or "XAmzContentSHA256Mismatch" or "InvalidPart" or "InvalidPartOrder" => StorageReason.Corrupt,
            "NoSuchBucket" => StorageReason.Invalid,
            "NoSuchKey" or "NoSuchUpload" => StorageReason.NotFound,
            "ConditionalRequestConflict" or "PreconditionFailed" => refusal,
            "InvalidObjectState" => StorageReason.PreconditionFailed,
            "InvalidRange" => StorageReason.RangeNotSatisfiable,
            "ExpiredToken" or "InvalidToken" or "AccessDenied" => StorageReason.AccessDenied,
            "NotImplemented" => StorageReason.Unsupported,
            _ => None,
        };

    private static Option<StorageReason> Reason(Exception thrown, StorageReason refusal)
        => thrown switch {
            OperationCanceledException => None,
            AmazonUnmarshallingException => StorageReason.Unreadable,
            AmazonServiceException service => CodeReason(service.ErrorCode, refusal) || service.StatusCode switch {
                HttpStatusCode.TooManyRequests => StorageReason.Throttled,
                HttpStatusCode.NotFound => StorageReason.NotFound,
                HttpStatusCode.PreconditionFailed => refusal,
                HttpStatusCode.RequestedRangeNotSatisfiable => StorageReason.RangeNotSatisfiable,
                HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => StorageReason.AccessDenied,
                HttpStatusCode.NotImplemented => StorageReason.Unsupported,
                HttpStatusCode.Conflict or >= HttpStatusCode.InternalServerError => StorageReason.Unavailable,
                _ => StorageReason.Invalid,
            },
            FileNotFoundException or DirectoryNotFoundException => StorageReason.NotFound,
            UnauthorizedAccessException => StorageReason.AccessDenied,
            AmazonClientException or HttpRequestException or IOException or TimeoutException => StorageReason.Unavailable,
            { InnerException: { } cause } => Reason(cause, refusal),
            _ => None,
        };

    // --- [OBJECTS]

    internal IO<Option<ObjectMetadata>> Head(string key)
        => Head(key, response => ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata));

    internal IO<Option<T>> Head<T>(string key, Func<GetObjectMetadataResponse, Fin<T>> read)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Name, Key = StorageKey(key) }, token))
            .Bind(response => IO.lift(read(response))));

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read, Option<Revision> revision = default)
        => Found(((read, revision.IsNone ? _downloads : null) switch {
            (BlobRead.Full or BlobRead.Verified, { } downloads) =>
                from response in use(Send(key, (_, token) => downloads.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                    BucketName = Name,
                    Key = StorageKey(key),
                    MultipartDownloadType = MultipartDownloadType.RANGE,
                    PartSize = PartSize,
                    MaxInMemoryParts = config.ConcurrentServiceRequests,
                }, token), StorageReason.Conflict))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response, response.ResponseStream, key, metadata.Blob.ByteCount)),
            (BlobRead.Full or BlobRead.Verified, null) or (BlobRead.Range, _) =>
                from response in use(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                    BucketName = Name,
                    Key = StorageKey(key),
                    EtagToMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                    ByteRange = read is BlobRead.Range { Offset: var offset, Length: var length }
                        ? length.Filter(count => count - 1 <= long.MaxValue - offset)
                            .Map(count => new ByteRange(offset, offset + (count - 1)))
                            .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-")))
                        : null,
                }, token), StorageReason.Conflict))
                from total in IO.lift(read switch {
                    BlobRead.Range range => RangeLength(key, response, range.Offset, range.Length),
                    BlobRead.Full or BlobRead.Verified => Fault.Unless(response.HttpStatusCode is HttpStatusCode.OK, StorageReason.Unreadable, (key, response.HttpStatusCode))
                        .Map(_ => response.Headers.ContentLength),
                })
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, total, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response, response.ResponseStream, key, response.Headers.ContentLength)),
        })
            .Bind(opened => IO.lift(Fault.Unless(revision.ForAll(expected => opened.Metadata.Blob.Revision == expected), StorageReason.Conflict, (key, revision)))
                .Map(_ => opened))
            .Bind(opened => Verified(key, read, opened.Metadata, opened.Content))
            .BracketFail());

    private static Fin<long> RangeLength(string key, GetObjectResponse response, long offset, Option<long> length)
        => response.HttpStatusCode is HttpStatusCode.PartialContent
            && ContentRangeHeaderValue.TryParse(response.ContentRange, out ContentRangeHeaderValue? range)
            && range is { From: long first, To: long last, Length: long total }
            && string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase)
            && first == offset && last >= first && total > last
            && response.Headers.ContentLength == last - first + 1
            && response.Headers.ContentLength == length.Fold(total - first, static (available, requested) => long.Min(available, requested))
            ? total
            : Fault.Of(StorageReason.Unreadable, (Key: key, response.ContentRange));

    private static IO<(ObjectMetadata Metadata, Stream Content)> Verified(string key, BlobRead read, ObjectMetadata metadata, Stream content)
        => IO.lift(Fin<(ObjectMetadata Metadata, Stream Content)> () => read switch {
            BlobRead.Full or BlobRead.Range => (metadata, content),
            BlobRead.Verified => metadata.Blob.Digest
                .ToFin(Fault.Of(StorageReason.Unreadable, key))
                .Map(digest => (Metadata: metadata, Content: (Stream)new DigestStream(
                    content,
                    digest.Kind,
                    limit: metadata.Blob.ByteCount < long.MaxValue ? Some(metadata.Blob.ByteCount + 1) : None,
                    expected: digest,
                    expectedLength: metadata.Blob.ByteCount))),
        });

    internal IO<Seq<BlobMeta>> Listed(Page page)
        => Answered(page.Prefix.IfNone(Name), IO.liftAsync(env => EntriesAsync(page).Select(found => Describe(found).ThrowIfFail())
                .ToArrayAsync(env.Token).AsTask()))
            .Map(static found => toSeq(found));

    internal IO<long> Scan(Page page, Func<BlobMeta, IO<bool>> visit)
        => (from scope in IO.env
            from rows in useAsync(IO.lift(() => EntriesAsync(page).GetAsyncEnumerator(scope.Token)))
            let next = Answered(page.Prefix.IfNone(Name), IO.liftVAsync(rows.MoveNextAsync))
            from count in +Monad.recur(0L, visited => next.Bind(available => available
                ? IO.lift(() => Describe(rows.Current)).Bind(visit).Map(keep => keep
                    ? Next.Loop<long, long>(checked(visited + 1))
                    : Next.Done<long, long>(checked(visited + 1)))
                : IO.pure(Next.Done<long, long>(visited))))
            select count).Bracket();

    private IAsyncEnumerable<S3Object> EntriesAsync(Page page) {
        IAsyncEnumerable<S3Object> rows = client.Paginators.ListObjectsV2(new ListObjectsV2Request {
            BucketName = Name,
            Prefix = StoragePrefix(page.Prefix),
            StartAfter = StorageCursor(page.After),
            MaxKeys = page.Limit.Map(static count => int.Min(count, 1_000)).ToNullable(),
        }).S3Objects;
        if (NamespacePrefix.Length > 0)
            rows = rows.Where(item => item.Key.Length > NamespacePrefix.Length);

        return page.Limit.Fold(rows, static (objects, count) => objects.Take(count));
    }

    private Fin<BlobMeta> Describe(S3Object held) => PublicKey(held.Key).Bind(publicKey => ObjectMetadata.Listed(publicKey, held.ETag, held.LastModified, held.Size));

    internal IO<Option<Revision>> Tested(string key, Option<Precondition> when)
        => from held in Head(key, response => ObjectMetadata.Tag(key, response.ETag))
           from valid in IO.lift(when.Traverse(stated => stated.Met(held, key)).As())
           select held;

    internal IO<bool> Delete(string key, Option<Precondition> condition)
        => condition.IsNone
            ? from found in Tested(key, None)
              from deleted in found.Traverse(_ => Remove(key, None)).As()
              select deleted.IfNone(noneValue: false)
            : IO.lift(Conditions.Delete).Bind(_ =>
                Send(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest {
                    BucketName = Name, Key = StorageKey(key), IfMatch = condition.IfMatch,
                }, token), condition.Refusal)
                    .Map(static _ => true)
                | @catch(error => StorageReason.Conflict.IsCauseOf(error) && IsHttp412(error),
                    error => Tested(key, None).Bind(found => IO.fail<bool>(found.IsSome ? error : Fault.Of(StorageReason.NotFound, key, inner: error)))));

    internal IO<bool> Remove(string key, Option<Precondition> condition)
        => Found(Send(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = Name, Key = StorageKey(key), IfMatch = condition.IfMatch,
        }, token), condition.Refusal))
            .Map(static found => found.IsSome);

    internal IO<Unit> RemoveAll(Seq<string> keys)
        => Bounded(toSeq(keys.Distinct(StringComparer.Ordinal).Chunk(1_000)).Strict(), batch => Removed(batch)
                .Map(static _ => Option<Error>.None).IfFail(static error => IO.pure(Some(error))))
            .Bind(static result => result.Somes().Strict() switch {
                { IsEmpty: true } => IO.pure(unit),
                var failures => IO.fail<Unit>(Error.Many(failures)),
            });

    internal IO<Seq<(int Id, Option<Error> Failure)>> RemoveConditionalBatch((int Id, string Key, Revision Revision)[] batch)
        => Answered(Name, IO.liftAsync(env => client.DeleteObjectsAsync(new DeleteObjectsRequest {
            BucketName = Name,
            Objects = [.. batch.Select(item => new KeyVersion { Key = StorageKey(item.Key), ETag = item.Revision.To() })],
            Quiet = false,
        }, env.Token))
                .IfFail(Partial))
            .Bind(response => {
                FrozenSet<string> deleted = toSeq(response.DeletedObjects ?? [])
                    .Choose(item => Optional(item.Key).Bind(key => PublicKey(key).ToOption()))
                    .ToFrozenSet(StringComparer.Ordinal);
                HashMap<string, DeleteError> errors = toSeq(response.DeleteErrors ?? [])
                    .Choose(failure => Optional(failure.Key).Bind(key => PublicKey(key).ToOption()).Map(publicKey => (Key: publicKey, Failure: failure)))
                    .Fold(HashMap<string, DeleteError>(), static (acc, row) => acc.TryAdd(row.Key, row.Failure));
                return toSeq(batch).MapM(item => ClassifyConditionalBatchOutcome(item.Key, deleted, errors).Map(failure => (item.Id, Failure: failure)));
            });

    private IO<Option<Error>> ClassifyConditionalBatchOutcome(string key, FrozenSet<string> deleted, HashMap<string, DeleteError> errors)
        => deleted.Contains(key)
            ? IO.pure(Option<Error>.None)
            : errors.Find(key).Match(
                Some: failure => failure.Code switch {
                    "NoSuchKey" => IO.pure(Some<Error>(Fault.Of(StorageReason.NotFound, key, inner: Optional(failure.Message).Map(Error.New)))),
                    "PreconditionFailed" => Tested(key, None).Map(found => Some<Error>(
                        Fault.Of(found.IsSome ? StorageReason.Conflict : StorageReason.NotFound, key, inner: Optional(failure.Message).Map(Error.New)))),
                    _ => IO.pure(Some<Error>(Fault.Of(
                        CodeReason(failure.Code, StorageReason.Conflict).IfNone(StorageReason.Unavailable),
                        key,
                        inner: Optional(failure.Message).Map(Error.New)))),
                },
                None: () => IO.pure(Some<Error>(Fault.Of(StorageReason.Unreadable, key))));

    private IO<Unit> Removed(string[] batch)
        => Answered(Name, IO.liftAsync(env => client.DeleteObjectsAsync(new DeleteObjectsRequest {
            BucketName = Name,
            Objects = [.. batch.Select(key => new KeyVersion { Key = StorageKey(key) })],
            Quiet = true,
        }, env.Token))
            .IfFail(Partial))
            .Bind(response => toSeq(response.DeleteErrors ?? []).Choose(Refused) switch {
                { IsEmpty: true } => IO.pure(unit),
                var failures => IO.fail<Unit>(Error.Many(failures)),
            });

    private static IO<DeleteObjectsResponse> Partial(Error error)
        => error.Exception.Match(
            Some: thrown => thrown is DeleteObjectsException { Response: { } response } && ((response.DeleteErrors?.Count ?? 0) > 0 || (response.DeletedObjects?.Count ?? 0) > 0)
                ? IO.pure(response)
                : IO.fail<DeleteObjectsResponse>(error),
            None: () => IO.fail<DeleteObjectsResponse>(error));

    private Option<Error> Refused(DeleteError failure) {
        StorageReason reason = CodeReason(failure.Code, StorageReason.PreconditionFailed).IfNone(StorageReason.Unavailable);
        string subject = Optional(failure.Key).Bind(key => PublicKey(key).ToOption()).IfNone(Name);
        return reason == StorageReason.NotFound
            ? None
            : Some<Error>(Fault.Of(reason, subject, inner: Optional(failure.Message).Map(static message => Error.New(message))));
    }

    // --- [DIGESTS]

    internal IO<ObjectMetadata> Digested(ObjectMetadata held, DigestKind kind)
        => held.Digests.ContainsKey(kind)
            ? IO.pure(held)
            : Read(held.Blob.Key, new BlobRead.Full(), Some(held.Blob.Revision))
                .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, held.Blob.Key))))
                .Using(opened => Digest(opened.Content, kind, held.Blob.ByteCount),
                    static opened => IO.liftVAsync(() => opened.Content.DisposeAsync().ToUnit()))
                .MapFail(error => StorageReason.Conflict.IsCauseOf(error) ? Fault.Of(StorageReason.Corrupt, held.Blob.Key, inner: error) : error)
                .Map(digest => held with { Digests = held.Digests.Add(kind, digest) });

    internal static IO<ContentDigest> Digest(Stream content, DigestKind kind, long length)
        => IO.lift(() => new DigestStream(
                content,
                kind,
                limit: length < long.MaxValue ? Some(length + 1) : None,
                leaveOpen: true,
                expectedLength: length))
            .Using(static hashing => IO.liftAsync(env => hashing.CopyToAsync(Stream.Null, env.Token).ToUnit())
                .Bind(_ => IO.lift(hashing.Complete())));

    // --- [UPLOADS]

    internal IO<Seq<MultipartUpload>> Uploads(Option<string> prefix)
        => Pages(prefix.IfNone(Name), pages => pages.ListMultipartUploads(new ListMultipartUploadsRequest {
            BucketName = Name,
            Prefix = StoragePrefix(prefix),
        }).Uploads);

    internal IO<Unit> Abort(string key, string uploadId)
        => Found(Send(uploadId, (s3, token) => s3.AbortMultipartUploadAsync(new AbortMultipartUploadRequest {
            BucketName = Name, Key = StorageKey(key), UploadId = uploadId,
        }, token)))
            .Map(static _ => unit);

    // --- [PROBES]

    internal IO<Unit> Open()
        => (address.Conditions switch {
            S3Conditions.Assumed => IO.pure<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead)>((
                unit,
                unit,
                unit,
                Fault.Of(StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Post, Header: nameof(KeyVersion.ETag))),
                unit)),
            S3Conditions.Verified => IO.lift(ProbeKey).Bind(Probe),
        })
            .Bind(conditions => IO.lift(() => Conditions = conditions).Map(static _ => unit));

    private string ProbeKey() {
        string candidate = $"probe-{Guid.CreateVersion7():N}";
        return Encoding.UTF8.GetByteCount(StorageKey(candidate)) <= 1024 ? candidate : "p";
    }

    private IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead)> Probe(string probe) {
        S3Upload create = new(this, probe, UploadBody.Of(ReadOnlyMemory<byte>.Empty), new BlobHeaders(), HashMap<DigestKind, ContentDigest>(), WriteConditions.Absent);
        S3Upload unconditional = create with { When = None };
        return (
            from initial in create.Whole().Map(static tag => (Created: true, Tag: tag))
                | @catch(StorageReason.Unsupported.IsCauseOf, _ => unconditional.Whole().Map(static tag => (Created: false, Tag: tag)))
            from absent in initial.Created ? Refused(create.Whole(), StorageReason.Taken) : IO.pure(value: false)
            from stale in IO.lift(StaleRevision(initial.Tag))
            from pinnedRead in ProbePinnedRead(probe, stale, initial.Tag)
            from replaceResult in ProbeReplace(create, stale, initial.Tag)
            from batchResult in ProbeBatchDelete(probe, unconditional, replaceResult.CurrentTag)
            from deleteStale in IO.lift(StaleRevision(batchResult.CurrentTag))
            from deleteReject in Refused(Remove(probe, Some<Precondition>(new Precondition.Matching(deleteStale))), StorageReason.Conflict)
            from deleteAccept in deleteReject
                ? (Remove(probe, Some<Precondition>(new Precondition.Matching(batchResult.CurrentTag)))
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                        static _ => IO.pure(value: false)))
                : IO.pure(value: false)
            select (
                Conditions: (
                    Create: Fault.Unless(absent, StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfNoneMatch))),
                    Replace: Fault.Unless(replaceResult.Supported, StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfMatch))),
                    Delete: Fault.Unless(deleteAccept, StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Delete, Header: nameof(DeleteObjectRequest.IfMatch))),
                    BatchDelete: Fault.Unless(batchResult.Supported, StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Post, Header: nameof(KeyVersion.ETag))),
                    PinnedRead: Fault.Unless(pinnedRead, StorageReason.Unsupported, (Name, NamespacePrefix, address.Endpoint, HttpMethod.Get, Header: nameof(GetObjectRequest.EtagToMatch)))),
                Removed: deleteAccept))
            .Ensuring(outcome => outcome.Match(
                Succ: held => held.Removed ? IO.pure(value: true) : Remove(probe, None).IfFail(Fail: false),
                Fail: _ => Remove(probe, None).IfFail(Fail: false)))
            .Map(static held => held.Conditions);
    }

    private IO<bool> ProbePinnedRead(string probe, Revision stale, Revision actual)
        => (ProbeGet(probe, stale).Map(static _ => false)
                | @catch(StorageReason.Conflict.IsCauseOf, static _ => IO.pure(value: true))
                | @catch(static error => StorageReason.Unsupported.IsCauseOf(error) || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                    static _ => IO.pure(value: false)))
            .Bind(rejected => rejected
                ? ProbeGet(probe, actual).Map(tag => tag == actual)
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error)
                        || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                        static _ => IO.pure(value: false))
                : IO.pure(value: false));

    private IO<Revision> ProbeGet(string probe, Revision etag)
        => use(Send(probe, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
            BucketName = Name, Key = StorageKey(probe), EtagToMatch = etag.To(),
        }, token), StorageReason.Conflict))
            .Bind(response => IO.lift(ObjectMetadata.Tag(probe, response.ETag)))
            .Bracket();

    private static IO<(bool Supported, Revision CurrentTag)> ProbeReplace(S3Upload create, Revision stale, Revision actual)
        => Refused((create with { When = Some<Precondition>(new Precondition.Matching(stale)) }).Whole(), StorageReason.Conflict)
            .Bind(rejected => rejected
                ? (create with { Body = UploadBody.Of("x"u8.ToArray()), When = Some<Precondition>(new Precondition.Matching(actual)) }).Whole()
                    .Map(next => (Supported: true, CurrentTag: next))
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                        _ => IO.pure((Supported: false, CurrentTag: actual)))
                : IO.pure((Supported: false, CurrentTag: actual)));

    private IO<(bool Supported, Revision CurrentTag)> ProbeBatchDelete(string probe, S3Upload unconditional, Revision current)
        => from stale in IO.lift(StaleRevision(current))
           from attempt in ProbeBatchDeleteRequest(probe, stale)
           from outcome in attempt switch {
               BatchProbeOutcome.Rejected =>
                   Head(probe).Bind(stillPresent => stillPresent.IsNone
                       ? unconditional.Whole().Map(fresh => (Supported: false, CurrentTag: fresh))
                       : ProbeBatchDeleteRequest(probe, current).Bind(matched => matched is BatchProbeOutcome.Deleted
                           ? unconditional.Whole().Map(fresh => (Supported: true, CurrentTag: fresh))
                           : IO.pure((Supported: false, CurrentTag: current)))),
               BatchProbeOutcome.Deleted => unconditional.Whole().Map(fresh => (Supported: false, CurrentTag: fresh)),
               BatchProbeOutcome.Failed => IO.pure((Supported: false, CurrentTag: current)),
           }
           select outcome;

    private enum BatchProbeOutcome {
        Rejected,
        Deleted,
        Failed,
    }

    private IO<BatchProbeOutcome> ProbeBatchDeleteRequest(string probe, Revision etag)
        => Answered(probe, IO.liftAsync(env => client.DeleteObjectsAsync(new DeleteObjectsRequest {
            BucketName = Name,
            Objects = [new KeyVersion { Key = StorageKey(probe), ETag = etag.To() }],
            Quiet = false,
        }, env.Token))
                .IfFail(Partial))
            .Map(response => {
                string storage = StorageKey(probe);
                bool hasRejection = (response.DeleteErrors ?? []).Exists(err =>
                    string.Equals(err.Key, storage, StringComparison.Ordinal) && CodeReason(err.Code, StorageReason.Conflict) == Some(StorageReason.Conflict));
                bool hasDeleted = (response.DeletedObjects ?? []).Exists(del => string.Equals(del.Key, storage, StringComparison.Ordinal));
                return (hasRejection, hasDeleted) switch {
                    (true, false) => BatchProbeOutcome.Rejected,
                    (false, true) => BatchProbeOutcome.Deleted,
                    _ => BatchProbeOutcome.Failed,
                };
            })
            | @catch(static error => StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error)
                || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Unreadable.IsCauseOf(error)
                || StorageReason.Conflict.IsCauseOf(error) || StorageReason.PreconditionFailed.IsCauseOf(error),
                static _ => IO.pure(BatchProbeOutcome.Failed));

    private static Fin<Revision> StaleRevision(Revision actual) => Revision.From(actual.To() is "\"0\"" ? "\"1\"" : "\"0\"");

    private static IO<bool> Refused<T>(IO<T> request, StorageReason expected)
        => request.Map(static _ => false)
            | @catch(expected.IsCauseOf, static _ => IO.pure(value: true))
            | @catch(StorageReason.Unsupported.IsCauseOf, static _ => IO.pure(value: false));
}

file sealed class ObjectStream(IDisposable response, Stream content, string key, long length) : Stream {
    private long _remaining = length;
    private int _disposed;

    public override bool CanRead => content.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining; set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(content.Read(buffer));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(await content.ReadAsync(buffer, cancellationToken).ConfigureAwait(false));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0) {
            try {
                await content.DisposeAsync().ConfigureAwait(false);
            } finally {
                response.Dispose();
            }
        }

        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        using IDisposable? owned = disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? response : null;
        base.Dispose(disposing);
    }

    private int Consumed(int count) {
        _remaining = (count, _remaining) switch {
            (0, not 0) => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position)).Throw<long>(),
            (var read, var remaining) when read > remaining => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position + read)).Throw<long>(),
            (var read, var remaining) => remaining - read,
        };
        return count;
    }
}
