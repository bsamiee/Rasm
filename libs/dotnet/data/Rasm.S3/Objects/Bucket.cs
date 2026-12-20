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
using Rasm.S3.Transfers;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3.Objects;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Bucket(S3Address address, Protocol protocol, TransferUtilityConfig config, IAmazonS3 client, bool ownsClient, string namespacePrefix,
    IO<Instant> now) : IDisposable {
    internal const int DeleteLimit = 1_000;

    private readonly TransferUtility? _downloads = address.ParallelDownloads ? new(client, config) : null;
    private readonly ConcurrentDictionary<UploadAttemptKey, MultipartSession> _ownedUploads = new();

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
        using IDisposable? owned = ownsClient ? client : null;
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

    internal Option<MultipartSession> FindOwnedUpload(UploadAttemptKey key) => _ownedUploads.TryGetValue(key, out MultipartSession? held) ? Some(held) : None;

    internal void TrackOwnedUpload(UploadAttemptKey key, MultipartSession upload) => _ownedUploads[key] = upload;

    internal void ForgetOwnedUpload(UploadAttemptKey key, MultipartSession upload) => _ = _ownedUploads.TryRemove(new KeyValuePair<UploadAttemptKey, MultipartSession>(key, upload with { Held = default }));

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

    internal static Option<StorageReason> CodeReason(string? code, StorageReason refusal)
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
            { InnerException: OperationCanceledException } => None,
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

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read, Option<Revision> revision = default) {
        return Found((read, revision.IsNone ? _downloads : null) switch {
            (BlobRead.Full or BlobRead.Verified, { } downloads) =>
                Open(Send(key, (_, token) => downloads.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                    BucketName = Name,
                    Key = StorageKey(key),
                    MultipartDownloadType = MultipartDownloadType.RANGE,
                    PartSize = PartSize,
                    MaxInMemoryParts = config.ConcurrentServiceRequests,
                }, token), StorageReason.Conflict),
                    static response => (response.ResponseStream, response.ETag, response.LastModified, response.Headers, response.Metadata),
                    static response => response.Headers.ContentLength),
            (BlobRead.Full or BlobRead.Verified, null) or (BlobRead.Range, _) =>
                Open(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                    BucketName = Name,
                    Key = StorageKey(key),
                    EtagToMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                    ByteRange = read is BlobRead.Range { Offset: var offset, Length: var length }
                        ? length.Filter(count => count - 1 <= long.MaxValue - offset)
                            .Map(count => new ByteRange(offset, offset + (count - 1)))
                            .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-")))
                        : null,
                }, token), StorageReason.Conflict),
                    static response => (response.ResponseStream, response.ETag, response.LastModified, response.Headers, response.Metadata),
                    response => read switch {
                        BlobRead.Range range => RangeLength(key, response, range.Offset, range.Length),
                        BlobRead.Full or BlobRead.Verified => Fault.Unless(
                            response.HttpStatusCode is HttpStatusCode.OK, StorageReason.Unreadable, (key, response.HttpStatusCode))
                            .Map(_ => response.Headers.ContentLength),
                    }),
        });

        IO<(ObjectMetadata Metadata, Stream Content)> Open<T>(IO<T> acquired,
            Func<T, (Stream Content, string? ETag, DateTime? Modified, HeadersCollection Headers, MetadataCollection Metadata)> describe,
            Func<T, Fin<long>> byteCount) where T : IDisposable
            => acquired.Transferring(response => IO.lift(() => {
                (Stream content, string? etag, DateTime? modified, HeadersCollection headers, MetadataCollection attributes) = describe(response);
                return from total in byteCount(response)
                       from metadata in ObjectMetadata.From(key, etag, modified, total, headers, attributes)
                       from pinned in Fault.Unless(revision.ForAll(expected => metadata.Blob.Revision == expected), StorageReason.Conflict, (key, revision))
                       select (Metadata: metadata, Content: (Stream)new ObjectStream(response, content, key, headers.ContentLength));
            }), static response => IO.lift(response.Dispose));
    }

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
        return page.Limit.Fold(NamespacePrefix.Length is 0 ? rows : rows.Where(item => item.Key.Length > NamespacePrefix.Length),
            static (objects, count) => objects.Take(count));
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
        => Bounded(toSeq(keys.Distinct(StringComparer.Ordinal).Chunk(DeleteLimit)).Strict(), batch =>
                DeleteObjects(Name, [.. batch.Select(key => new KeyVersion { Key = StorageKey(key) })], quiet: true)
                    .Map(response => toSeq(response.DeleteErrors ?? []).Choose(Refused).Strict())
                    .IfFail(static error => IO.pure(Seq(error))))
            .Bind(static result => result.Flatten().Strict() switch {
                { IsEmpty: true } => IO.pure(unit),
                var failures => IO.fail<Unit>(Error.Many(failures)),
            });

    internal IO<Seq<(int Id, Option<Error> Failure)>> RemoveConditionalBatch((int Id, string Key, Revision Revision)[] batch)
        => DeleteObjects(Name, [.. batch.Select(item => new KeyVersion { Key = StorageKey(item.Key), ETag = item.Revision.To() })], quiet: false)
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

    internal IO<DeleteObjectsResponse> DeleteObjects(string subject, List<KeyVersion> keys, bool quiet)
        => Send(subject, async (s3, token) => {
            try {
                return await s3.DeleteObjectsAsync(new DeleteObjectsRequest { BucketName = Name, Objects = keys, Quiet = quiet }, token).ConfigureAwait(false);
            } catch (DeleteObjectsException failure) when (failure.Response is { } response
                && (response.DeleteErrors is { Count: > 0 } || response.DeletedObjects is { Count: > 0 })) {
                return response;
            }
        });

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

    internal IO<Unit> Open()
        => new ConditionalRequests(this, address.Endpoint).Resolve(address.Conditions)
            .Bind(conditions => IO.lift(() => Conditions = conditions).Map(static _ => unit));
}
