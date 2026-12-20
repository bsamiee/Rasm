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
    private readonly SemaphoreSlim _requests = new(config.ConcurrentServiceRequests);
    private readonly SemaphoreSlim _download = new(1);
    private readonly ConcurrentDictionary<UploadAttemptKey, MultipartSession> _ownedUploads = new();
    private readonly ConcurrentDictionary<UploadAttemptKey, byte> _activeUploads = new();

    internal bool Has(S3Conditions conditions) => address.Conditions.IfNone(address.Profile switch {
        S3Profile.Standard => S3Conditions.PutAbsent | S3Conditions.PutMatching | S3Conditions.CopySource | S3Conditions.CopyAbsent | S3Conditions.CopyMatching
            | S3Conditions.CompleteAbsent | S3Conditions.CompleteMatching | S3Conditions.ReadMatching | S3Conditions.DeleteMatching | S3Conditions.DeleteManyMatching
            | S3Conditions.CopyPartSource,
        S3Profile.CloudflareR2 => S3Conditions.PutAbsent | S3Conditions.PutMatching | S3Conditions.CopySource | S3Conditions.CopyAbsent | S3Conditions.CopyMatching
            | S3Conditions.CompleteAbsent | S3Conditions.CompleteMatching | S3Conditions.ReadMatching,
        S3Profile.Compatible => S3Conditions.None,
    }).HasFlag(conditions);

    internal Fin<Unit> StageConditions => Requires(S3Conditions.PutAbsent | S3Conditions.PutMatching | S3Conditions.DeleteMatching | S3Conditions.ReadMatching);

    internal Fin<Unit> Requires(S3Conditions conditions) => Fault.Unless(Has(conditions), StorageReason.Unsupported, (Bucket: Name, Conditions: conditions));

    internal Fin<Page> Listing(Page page)
        => Fault.Unless(page.After.IsNone || address.OrderedListing, StorageReason.Unsupported, (Bucket: Name, Cursor: page.After)).Map(_ => page);

    internal S3Profile Profile => address.Profile;

    internal int WriterSpillBytes => address.WriterSpillBytes;

    internal TimeSpan LeaseDuration => address.StageLeaseDuration;

    internal string Name => address.Bucket;

    internal long PartSize => config.MinSizeBeforePartUpload;

    internal ChecksumAlgorithm? Algorithm
        => client.Config.RequestChecksumCalculation switch {
            RequestChecksumCalculation.WHEN_SUPPORTED => ChecksumAlgorithm.CRC64NVME,
            RequestChecksumCalculation.WHEN_REQUIRED => null,
        };

    public void Dispose() {
        _downloads?.Dispose();
        _requests.Dispose();
        _download.Dispose();
        using IDisposable? owned = ownsClient ? client : null;
    }

    // --- [NAMESPACE]

    internal string StorageKey(string publicKey) => namespacePrefix + publicKey;

    internal string? StoragePrefix(Option<string> publicPrefix)
        => publicPrefix.Match(
            Some: StorageKey,
            None: () => namespacePrefix.Length is 0 ? null : namespacePrefix);

    internal string? StorageCursor(Option<string> publicAfter) => publicAfter.Map(StorageKey).ValueUnsafe();

    internal Fin<string> PublicKey(string storageKey)
        => namespacePrefix.Length is 0
            ? storageKey
            : storageKey.StartsWith(namespacePrefix, StringComparison.Ordinal) && storageKey.Length > namespacePrefix.Length
                ? storageKey[namespacePrefix.Length..]
                : Fault.Of(StorageReason.Unreadable, (Prefix: namespacePrefix, Key: storageKey));

    internal Fin<string> ValidKey(string key)
        => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(StorageKey(key)) <= 1024, StorageReason.Invalid, key).Map(_ => key);

    // --- [OWNED_UPLOADS]

    internal Option<MultipartSession> FindOwnedUpload(UploadAttemptKey key) => _ownedUploads.TryGetValue(key, out MultipartSession? held) ? Some(held) : None;

    internal void TrackOwnedUpload(UploadAttemptKey key, MultipartSession upload) => _ownedUploads[key] = upload;

    internal void ForgetOwnedUpload(UploadAttemptKey key, MultipartSession upload) => _ = _ownedUploads.TryRemove(new KeyValuePair<UploadAttemptKey, MultipartSession>(key, upload with { Held = default }));

    internal IO<T> Uploading<T>(UploadAttemptKey key, IO<T> transfer)
        => IO.lift(() => Fault.Unless(_activeUploads.TryAdd(key, default), StorageReason.Contended, key))
            .Using(_ => transfer, held => IO.lift(() => _activeUploads.TryRemove(key, out _)).Map(static _ => unit));

    // --- [REQUESTS]

    internal IO<TResponse> Send<TResponse>(string subject, Func<IAmazonS3, CancellationToken, Task<TResponse>> request, Option<StorageReason> refusal = default)
        => Request(subject, request, refusal, mutating: false, reconcile: null);

    internal IO<TResponse> Change<TResponse>(object subject, Func<IAmazonS3, CancellationToken, Task<TResponse>> request,
        Option<StorageReason> refusal = default, IO<Option<TResponse>>? reconcile = null)
        => Request(subject, request, refusal, mutating: true, reconcile);

    private IO<TResponse> Request<TResponse>(object subject, Func<IAmazonS3, CancellationToken, Task<TResponse>> request,
        Option<StorageReason> refusal, bool mutating, IO<Option<TResponse>>? reconcile)
        => IO.liftVAsync(async env => {
            bool dispatched = false;
            try {
                await _requests.WaitAsync(env.Token).ConfigureAwait(false);
                try {
                    env.Token.ThrowIfCancellationRequested();
                    dispatched = true;
                    return await request(client, env.Token).ConfigureAwait(false);
                } finally {
                    _requests.Release();
                }
            } catch (Exception thrown) when (thrown is AmazonServiceException or AmazonClientException or HttpErrorResponseException or HttpRequestException
                or IOException or TimeoutException || (dispatched && mutating && thrown is OperationCanceledException)) {
                using EnvIO settled = EnvIO.New(env.Resources, CancellationToken.None, env.Source, env.SyncContext);
                Error cause = await Failure(subject, Error.New(thrown), refusal).RunAsync(settled).ConfigureAwait(false);
                return await (mutating && dispatched
                    ? Observe(thrown, cause)
                    : IO.fail<TResponse>(cause)).RunAsync(settled).ConfigureAwait(false);
            }

            IO<TResponse> Observe(Exception thrown, Error cause) {
                WriteDisposition disposition = thrown switch {
                    OperationCanceledException or HttpRequestException or IOException or TimeoutException or HttpErrorResponseException => WriteDisposition.Unknown,
                    AmazonServiceException { StatusCode: >= HttpStatusCode.InternalServerError } => WriteDisposition.Unknown,
                    AmazonServiceException { StatusCode: HttpStatusCode.Conflict } => WriteDisposition.NotStarted,
                    AmazonServiceException => StorageReason.Unavailable.IsCauseOf(cause) ? WriteDisposition.Unknown : WriteDisposition.NotStarted,
                    AmazonClientException => WriteDisposition.Unknown,
                    _ => WriteDisposition.NotStarted,
                };
                IO<Option<TResponse>> observation = reconcile is not null && (disposition is WriteDisposition.Unknown
                    || thrown is AmazonServiceException { StatusCode: HttpStatusCode.PreconditionFailed })
                    ? reconcile : IO.pure(Option<TResponse>.None);
                return observation.Try().runFin.As()
                    .Bind(observed => observed.Match(
                        Succ: found => IO.lift(found.ToFin(new StorageFailure(disposition, subject, cause))),
                        Fail: error => IO.fail<TResponse>(new StorageFailure(WriteDisposition.Unknown, subject, cause + error))));
            }
        });

    internal IO<Seq<T>> Pages<T>(string subject, Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list)
        => Answered(subject, IO.liftAsync(env => list(client.Paginators).ToArrayAsync(env.Token).AsTask())).Map(static rows => toSeq(rows));

    internal IO<Seq<string>> DirectChildren(string publicPrefix)
        => IO.lift(() => client.Paginators.ListObjectsV2(new ListObjectsV2Request {
            BucketName = Name,
            Prefix = StorageKey(publicPrefix),
            Delimiter = "/",
        }).Responses).Bind(rows => rows.FoldWhileM(Seq<string>(), (children, page) =>
            IO.lift((toSeq(page.CommonPrefixes ?? []) + toSeq(page.S3Objects ?? []).Map(static item => item.Key))
                .Traverse(PublicKey).As()).Map(keys => Next.Loop<Seq<string>, Seq<string>>(children + keys)),
            identity, (_, error) => Failure(publicPrefix, error)));

    internal IO<Uri> Sign(string key, HttpVerb verb, Instant expires, Option<Action<GetPreSignedUrlRequest>> configure)
        => Send(key, (s3, token) => {
            token.ThrowIfCancellationRequested();
            GetPreSignedUrlRequest request = new() {
                BucketName = Name, Key = StorageKey(key), Verb = verb, Expires = expires.ToDateTimeUtc(), Protocol = protocol,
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
                    async (row, token) => {
                        using EnvIO local = EnvIO.New(env.Resources, token, env.Source, env.SyncContext);
                        results[row.Index] = await step(row.Item).RunAsync(local).ConfigureAwait(false);
                    }).ConfigureAwait(false);
                return toSeq(results);
            }),
        };

    // --- [FAILURES]

    internal static IO<Option<T>> Found<T>(IO<T> sent) => sent.Map(static held => Some(held)) | @catch(StorageReason.NotFound.IsCauseOf, static _ => IO.pure(Option<T>.None));

    internal IO<T> Answered<T>(object subject, IO<T> effect, Option<StorageReason> refusal = default)
        => effect.IfFail(error => Failure(subject, error, refusal).Bind(IO.fail<T>));

    private IO<Error> Failure(object subject, Error error, Option<StorageReason> refusal = default)
        => error.Exception
            .Bind(thrown => Reason(thrown, refusal.IfNone(StorageReason.PreconditionFailed))
                .Map(reason => (Reason: reason, Thrown: thrown)))
            .Match(
                Some: mapped => (mapped.Reason == StorageReason.Throttled || mapped.Reason == StorageReason.Unavailable
                        ? RetryAfterHeader(mapped.Thrown)
                        : Option<RetryConditionHeaderValue>.None)
                    .Match(
                        Some: parsed => parsed switch {
                            { Delta: { } delta } when delta > TimeSpan.Zero
                                => IO.pure<Error>(mapped.Reason.WithRetryAfter(subject, NodaTime.Duration.FromTimeSpan(delta), inner: error)),
                            { Date: { } date } => now.Bind(at => Instant.FromDateTimeOffset(date) - at is var span && span > NodaTime.Duration.Zero
                                ? IO.pure<Error>(mapped.Reason.WithRetryAfter(subject, span, inner: error))
                                : IO.pure<Error>(Fault.Of(mapped.Reason, subject, inner: error))),
                            _ => IO.pure<Error>(Fault.Of(mapped.Reason, subject, inner: error)),
                        },
                        None: () => IO.pure<Error>(Fault.Of(mapped.Reason, subject, inner: error))),
                None: () => IO.pure(error));

    internal static ErrorException? Translate(string key, Exception thrown)
        => Reason(thrown, StorageReason.PreconditionFailed)
            .Map(reason => Fault.Of(reason, key, inner: Error.New(thrown)).ToErrorException())
            .ValueUnsafe();

    internal static bool IsHttp412(Error error)
        => error.CausalChain().Any(static cause =>
            cause.Exception.Exists(static thrown => thrown is AmazonServiceException { StatusCode: HttpStatusCode.PreconditionFailed }));

    private static Option<RetryConditionHeaderValue> RetryAfterHeader(Exception thrown)
        => thrown switch {
            HttpErrorResponseException { Response: { } response } when response.IsHeaderPresent("Retry-After")
                && RetryConditionHeaderValue.TryParse(response.GetHeaderValue("Retry-After"), out RetryConditionHeaderValue? parsed) => Some(parsed),
            { InnerException: { } inner } => RetryAfterHeader(inner),
            _ => None,
        };

    internal static Option<StorageReason> CodeReason(string? code, StorageReason refusal)
        => code switch {
            "RequestTimeout" or "RequestTimeTooSkewed" or "OperationAborted" or "InternalError" or "ServiceUnavailable" => StorageReason.Unavailable,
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

    internal IO<Option<ObjectMetadata>> Head(string key, Option<string> version = default)
        => Head(key, response => ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength,
            response.Headers, response.Metadata, response.VersionId), version);

    internal IO<Option<T>> Head<T>(string key, Func<GetObjectMetadataResponse, Fin<T>> read, Option<string> version = default)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest {
            BucketName = Name, Key = StorageKey(key), VersionId = version.ValueUnsafe(),
        }, token))
            .Bind(response => IO.lift(read(response))));

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read, Option<Revision> revision = default, Option<string> version = default) {
        return Found((read, _downloads) switch {
            (BlobRead.Full or BlobRead.Verified, { } downloads) => IO.liftAsync(env => _download.WaitAsync(0, env.Token)).Transferring(
                    admitted => admitted ? Open(Send(key, (_, token) => downloads.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                        BucketName = Name,
                        Key = StorageKey(key),
                        MultipartDownloadType = MultipartDownloadType.RANGE,
                        PartSize = PartSize,
                        MaxInMemoryParts = config.ConcurrentServiceRequests,
                        IfMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                        VersionId = version.ValueUnsafe(),
                    }, token), StorageReason.Conflict),
                        static response => (response.ResponseStream, response.ETag, response.LastModified, response.Headers, response.Metadata, response.VersionId),
                        static response => response.Headers.ContentLength, () => _download.Release()) : Direct(),
                    admitted => IO.lift(() => admitted ? _download.Release() : 0).Map(static _ => unit)),
            (BlobRead.Full or BlobRead.Verified, null) or (BlobRead.Range, _) => Direct(),
        });

        IO<(ObjectMetadata Metadata, Stream Content)> Direct()
            => Open(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                BucketName = Name,
                Key = StorageKey(key),
                EtagToMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                VersionId = version.ValueUnsafe(),
                ByteRange = read is BlobRead.Range { Offset: var offset, Length: var length }
                        ? length.Filter(count => count - 1 <= long.MaxValue - offset)
                            .Map(count => new ByteRange(offset, offset + (count - 1)))
                            .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-")))
                        : null,
            }, token), StorageReason.Conflict),
                    static response => (response.ResponseStream, response.ETag, response.LastModified, response.Headers, response.Metadata, response.VersionId),
                    response => read switch {
                        BlobRead.Range range => RangeLength(key, response, range.Offset, range.Length),
                        BlobRead.Full or BlobRead.Verified => Fault.Unless(
                            response.HttpStatusCode is HttpStatusCode.OK, StorageReason.Unreadable, (key, response.HttpStatusCode))
                            .Map(_ => response.Headers.ContentLength),
                    });

        IO<(ObjectMetadata Metadata, Stream Content)> Open<T>(IO<T> acquired,
            Func<T, (Stream Content, string? ETag, DateTime? Modified, HeadersCollection Headers, MetadataCollection Metadata, string? Version)> describe,
            Func<T, Fin<long>> byteCount, Action? release = null) where T : IDisposable
            => acquired.Transferring(response => IO.lift(() => {
                (Stream content, string? etag, DateTime? modified, HeadersCollection headers, MetadataCollection attributes, string? actualVersion) = describe(response);
                return from total in byteCount(response)
                       from metadata in ObjectMetadata.From(key, etag, modified, total, headers, attributes, actualVersion)
                       from pinned in Fault.Unless(revision.ForAll(expected => metadata.Blob.Revision == expected), StorageReason.Conflict, (key, revision))
                       select (Metadata: metadata, Content: (Stream)new ObjectStream(response, content, key, headers.ContentLength, release));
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

    internal IO<Seq<BlobMeta>> Listed(Page page, Func<string, bool>? visible = null)
        => Walk(page, Seq<BlobMeta>(), static (rows, item) => IO.pure(Next.Loop<Seq<BlobMeta>, Seq<BlobMeta>>(rows.Add(item))), visible);

    internal IO<long> Scan(Page page, Func<BlobMeta, IO<bool>> visit, Func<string, bool>? visible = null)
        => Walk(page, 0L, (visited, row) => visit(row).Map(keep => keep
                ? Next.Loop<long, long>(checked(visited + 1))
                : Next.Done<long, long>(checked(visited + 1))), visible);

    internal IO<T> Walk<T>(Page page, T initial, Func<T, BlobMeta, IO<Next<T, T>>> step, Func<string, bool>? visible = null)
        => IO.lift(() => EntriesAsync(page, visible)).Bind(rows => rows.FoldWhileM(initial,
            (state, row) => IO.lift(() => Describe(row)).Bind(item => step(state, item)), identity, (_, error) => Failure(page.Prefix.IfNone(Name), error)));

    private IAsyncEnumerable<S3Object> EntriesAsync(Page page, Func<string, bool>? visible) {
        IAsyncEnumerable<S3Object> rows = client.Paginators.ListObjectsV2(new ListObjectsV2Request {
            BucketName = Name,
            Prefix = StoragePrefix(page.Prefix),
            StartAfter = StorageCursor(page.After),
            MaxKeys = page.Limit.Map(static count => int.Min(count, 1_000)).ToNullable(),
        }).S3Objects;
        return page.Limit.Fold(rows.Where(item => item.Key.Length > namespacePrefix.Length && (visible is null || visible(item.Key))),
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
            : IO.lift(Requires(S3Conditions.DeleteMatching)).Bind(_ =>
                Change(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest {
                    BucketName = Name, Key = StorageKey(key), IfMatch = condition.IfMatch,
                }, token), condition.Refusal)
                    .Map(static _ => true)
                | @catch(error => StorageReason.Conflict.IsCauseOf(error) && IsHttp412(error),
                    error => Tested(key, None).Bind(found => IO.fail<bool>(found.IsSome ? error : Fault.Of(StorageReason.NotFound, key, inner: error)))));

    internal IO<bool> Remove(string key, Option<Precondition> condition)
        => Found(Change(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = Name, Key = StorageKey(key), IfMatch = condition.IfMatch,
        }, token), condition.Refusal))
            .Map(static found => found.IsSome);

    internal IO<Seq<Fin<bool>>> DeleteRound(Seq<(string Key, Option<Precondition> When)> items)
        => from observed in Bounded(items, item => (item.When.IsSome ? IO.pure(value: true) : Tested(item.Key, None).Map(static held => held.IsSome)).Try().runFin.As())
           let candidates = items.Zip(observed).Filter(static pair => pair.Second.IfFail(static _ => false)).Map(static pair => pair.First).Strict()
           let native = candidates.Filter(item => item.When.IsNone || Has(S3Conditions.DeleteManyMatching)).Strict()
           from grouped in Deleted(native)
           from individual in Bounded(candidates.Filter(item => item.When.IsSome && !Has(S3Conditions.DeleteManyMatching)).Strict(), item =>
               Delete(item.Key, item.When).Try().runFin.As().Map(result => (item.Key, result)))
           let outcomes = grouped.AddOrUpdateRange(individual)
           select items.Zip(observed).Map(pair => pair.Second.Bind(found => found
                ? outcomes.Find(pair.First.Key).ToFin(Fault.Of(StorageReason.Unreadable, pair.First.Key)).Bind(identity)
                : false)).Strict();

    private IO<HashMap<string, Fin<bool>>> Deleted(Seq<(string Key, Option<Precondition> When)> items)
        => items.IsEmpty ? IO.pure(HashMap<string, Fin<bool>>()) : Change(Name, async (s3, token) => {
            try {
                return await s3.DeleteObjectsAsync(new DeleteObjectsRequest {
                    BucketName = Name,
                    Objects = [.. items.Select(item => new KeyVersion { Key = StorageKey(item.Key), ETag = item.When.IfMatch })],
                    Quiet = false,
                }, token).ConfigureAwait(false);
            } catch (DeleteObjectsException failure) when (failure.Response is { } response
                && (response.DeleteErrors is { Count: > 0 } || response.DeletedObjects is { Count: > 0 })) {
                return response;
            }
        }).Bind(response => {
            FrozenSet<string> deleted = (response.DeletedObjects ?? []).Select(static row => row.Key).ToFrozenSet(StringComparer.Ordinal);
            HashMap<string, DeleteError> errors = toHashMap((response.DeleteErrors ?? []).Select(static row => (row.Key, row)));
            return items.MapM(item => Deleted(item.Key, item.When, deleted.Contains(StorageKey(item.Key)), errors.Find(StorageKey(item.Key)))
                .Try().runFin.As().Map(result => (item.Key, result))).Map(static rows => toHashMap(rows));
        }).IfFail(error => IO.pure(toHashMap(items.Map(item => (item.Key, Fin.Fail<bool>(error))))));

    private IO<bool> Deleted(string key, Option<Precondition> when, bool acknowledged, Option<DeleteError> issue) {
        return (acknowledged, issue) switch {
            (true, { IsNone: true }) => IO.pure(value: true),
            (false, _) => issue.Match(Some: Rejected, None: Unreadable),
            _ => Unreadable(),
        };

        IO<bool> Unreadable() => IO.fail<bool>(new StorageFailure(WriteDisposition.Unknown, key, Fault.Of(StorageReason.Unreadable, key)));

        IO<bool> Rejected(DeleteError failure)
            => (failure.Code, when.IsNone) switch {
                ("NoSuchKey" or "NoSuchUpload", true) => IO.pure(value: false),
                ("PreconditionFailed", false) => Tested(key, None).Bind(held =>
                    IO.fail<bool>(Fault.Of(held.IsSome ? when.Refusal : StorageReason.NotFound, key, inner: Optional(failure.Message).Map(Error.New)))),
                _ => IO.fail<bool>(Fault.Of(CodeReason(failure.Code, when.Refusal).IfNone(StorageReason.Unavailable), key, inner: Optional(failure.Message).Map(Error.New))),
            };
    }

    // --- [DIGESTS]

    internal IO<ObjectMetadata> Digested(ObjectMetadata held, DigestKind kind)
        => held.Digests.ContainsKey(kind)
            ? IO.pure(held)
            : Read(held.Blob.Key, new BlobRead.Full(), Some(held.Blob.Revision), held.Version)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, held.Blob.Key))))
                .Using(opened => ContentDigest.Compute(kind, opened.Content, held.Blob.ByteCount),
                    static opened => IO.liftVAsync(() => opened.Content.DisposeAsync().ToUnit()))
                .MapFail(error => StorageReason.Conflict.IsCauseOf(error) ? Fault.Of(StorageReason.Corrupt, held.Blob.Key, inner: error) : error)
                .Map(digest => held with { Digests = held.Digests.Add(kind, digest) });

    // --- [UPLOADS]

    internal IO<Seq<(string Key, string UploadId, Instant InitiatedAt)>> Uploads(Option<string> prefix)
        => Pages(prefix.IfNone(Name), pages => pages.ListMultipartUploads(new ListMultipartUploadsRequest {
            BucketName = Name,
            Prefix = StoragePrefix(prefix),
        }).Uploads).Bind(uploads => IO.lift(uploads.Filter(upload => namespacePrefix.Length is 0
            || !string.Equals(upload.Key, namespacePrefix, StringComparison.Ordinal)).Traverse(upload => upload switch {
            { Key: { Length: > 0 } key, UploadId: { Length: > 0 } uploadId, Initiated: { } initiated } =>
                PublicKey(key).Map(publicKey => (publicKey, uploadId, initiated.ToUniversalTime().ToInstant())),
                _ => Fin.Fail<(string, string, Instant)>(Fault.Of(StorageReason.Unreadable, (upload.Key, upload.UploadId))),
            }).As()));

    internal IO<Unit> Abort(string key, string uploadId)
        => Found(Change(uploadId, (s3, token) => s3.AbortMultipartUploadAsync(new AbortMultipartUploadRequest {
            BucketName = Name, Key = StorageKey(key), UploadId = uploadId,
        }, token)))
            .Map(static _ => unit);
}
