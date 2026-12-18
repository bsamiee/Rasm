using System.Collections.Generic;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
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

internal sealed class S3Interpreter(IO<Instant> now, Bucket objects, S3StageBackend staging, Option<S3Interpreter.DeleteBatch> batch = default)
    : StoreInterpreter(now) {
    protected override StageBackend Staging { get; } = staging;

    internal sealed class DeleteBatch {
        private readonly Atom<HashMap<string, int>> _scheduled = Atom(HashMap<string, int>());

        internal Seq<string> Keys => toSeq(_scheduled.Value.Keys);

        internal Atom<FrozenSet<string>> Deleted { get; } = Atom(FrozenSet<string>.Empty);

        internal IO<IO<bool>> Schedule(string key)
            => _scheduled.SwapIO(held => held.AddOrUpdate(key, static count => count + 1, 1))
                .Map(held => held[key] is 1 ? IO.lift(() => Deleted.Value.Contains(key)) : IO.pure(value: false));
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
           from found in Objects.Bounded(pending.Keys, key => Objects.Tested(key, None).Map(revision => revision.Map(_ => key)))
           let existing = found.Somes().Strict()
           from removed in Objects.RemoveAll(existing)
           let deleted = existing.ToFrozenSet(StringComparer.Ordinal)
           from stored in pending.Deleted.SwapIO(_ => deleted)
           from result in read
           select result;

    private static Fin<IO<IO<T>>> Plan<T>(Fin<IO<T>> plan) => plan.Map(static effect => effect.Map(IO.pure));

    internal static Fin<string> Key(string key) => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(key) <= 1024, DataReason.Invalid, key).Map(_ => key);

    // --- [BLOBS]

    protected override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Plan(Key(key).Map(valid => Objects.Head(valid).Map(static found => found.Map(static held => held.Blob))));

    protected override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Plan(Key(key).Map(valid => Objects.Read(valid, read).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content)))));

    internal Fin<IO<IO<Option<T>>>> Read<T>(string key, Revision revision, BlobRead read, Func<BlobMeta, Stream, IO<T>> consume)
        => Plan((Key(key), Fault.Unless(read is not BlobRead.Range range || (range.Offset >= 0 && range.Length.ForAll(static count => count > 0)),
                DataReason.RangeNotSatisfiable, (key, read)))
            .Apply((valid, _) => Objects.Read(valid, read, Some(revision)).Bind(found => found.Traverse(opened => IO.pure(opened.Content).Using(content =>
                from value in consume(opened.Metadata.Blob, content)
                from verified in when(read is BlobRead.Verified, IO.liftAsync(env => content.CopyToAsync(Stream.Null, env.Token).ToUnit()))
                select value)).As()))
            .As());

    protected override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Plan(S3Upload.Write(Objects, target, source, headers, when));

    protected override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => (Key(key), when.Stated)
            .Apply((valid, condition) => batch.Filter(_ => condition.IsNone).Match(
                Some: pending => pending.Schedule(valid),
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
        => Plan((Key(key), Fault.Unless(Enum.IsDefined(verb) && expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7),
                DataReason.Invalid, (key, verb, expiry)))
            .Apply((valid, _) => Now.Bind(at => Objects.Sign(valid, verb, at + expiry, configure)))
            .As());
}

internal sealed class Bucket(S3Address address, Protocol protocol, TransferUtilityConfig config, AmazonS3Client client) : IDisposable {
    private readonly TransferUtility? _downloads = address.ParallelDownloads ? new(client, config) : null;
    internal (Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete) Conditions { get; private set; }

    internal Fin<Unit> StageConditions => (Conditions.Create, Conditions.Replace, Conditions.Delete).Apply(static (_, _, _) => unit).As();

    internal TimeSpan LeaseDuration => address.StageLeaseDuration;

    internal Instant UtcNow => CorrectClockSkew.GetCorrectedUtcNowForEndpoint(address.Endpoint.GetLeftPart(UriPartial.Authority), client.Config).ToInstant();

    internal string Name => address.Bucket;

    internal Protocol Protocol { get; } = protocol;

    internal long PartSize => config.MinSizeBeforePartUpload;

    internal ChecksumAlgorithm? Algorithm
        => address.RequestChecksumCalculation switch {
            RequestChecksumCalculation.WHEN_SUPPORTED => ChecksumAlgorithm.CRC64NVME,
            RequestChecksumCalculation.WHEN_REQUIRED => null,
        };

    public void Dispose() {
        _downloads?.Dispose();
        client.Dispose();
    }

    // --- [REQUESTS]

    internal IO<TResponse> Send<TResponse>(string subject, Func<AmazonS3Client, CancellationToken, Task<TResponse>> request, Option<DataReason> refusal = default)
        => Answered(subject, IO.liftAsync(env => request(client, env.Token)), refusal);

    internal IO<Seq<T>> Pages<T>(string subject, Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list)
        => Send(subject, (s3, token) => list(s3.Paginators).ToArrayAsync(token).AsTask()).Map(static rows => toSeq(rows));

    internal IO<Uri> Sign(string key, HttpVerb verb, Instant expires, Option<Action<GetPreSignedUrlRequest>> configure)
        => Send(key, (s3, token) => {
            token.ThrowIfCancellationRequested();
            GetPreSignedUrlRequest request = new() {
                BucketName = Name, Key = key, Verb = verb, Expires = expires.ToDateTimeUtc(), Protocol = Protocol,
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

    internal IO<Option<T>> Head<T>(string key, Func<GetObjectMetadataResponse, Fin<T>> read)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Name, Key = key }, token))
            .Bind(response => IO.lift(read(response))));

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read, Option<Revision> revision = default)
        => Found(((read, _downloads) switch {
            (BlobRead.Full or BlobRead.Verified, { } downloads) =>
                from response in use(Send(key, (_, token) => downloads.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                    BucketName = Name,
                    Key = key,
                    IfMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                    MultipartDownloadType = MultipartDownloadType.RANGE,
                    PartSize = PartSize,
                    MaxInMemoryParts = config.ConcurrentServiceRequests,
                }, token), DataReason.Conflict))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response, response.ResponseStream, key, metadata.Blob.ByteCount)),
            (BlobRead.Full or BlobRead.Verified, null) or (BlobRead.Range, _) =>
                from response in use(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                    BucketName = Name,
                    Key = key,
                    EtagToMatch = revision.Map(static tag => tag.To()).ValueUnsafe(),
                    ByteRange = read is BlobRead.Range { Offset: var offset, Length: var length }
                        ? length.Filter(count => count - 1 <= long.MaxValue - offset)
                            .Map(count => new ByteRange(offset, offset + (count - 1)))
                            .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-")))
                        : null,
                }, token), DataReason.Conflict))
                from total in IO.lift(read switch {
                    BlobRead.Range range => RangeLength(key, response, range.Offset, range.Length),
                    BlobRead.Full or BlobRead.Verified => Fault.Unless(response.HttpStatusCode is HttpStatusCode.OK, DataReason.Unreadable, (key, response.HttpStatusCode))
                        .Map(_ => response.Headers.ContentLength),
                })
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, total, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: (Stream)new ObjectStream(response, response.ResponseStream, key, response.Headers.ContentLength)),
        })
            .Bind(opened => IO.lift(Fault.Unless(revision.ForAll(expected => opened.Metadata.Blob.Revision == expected), DataReason.Conflict, (key, revision)))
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
            : Fault.Of(DataReason.Unreadable, (Key: key, response.ContentRange));

    private static IO<(ObjectMetadata Metadata, Stream Content)> Verified(string key, BlobRead read, ObjectMetadata metadata, Stream content)
        => IO.lift(Fin<(ObjectMetadata Metadata, Stream Content)> () => read switch {
            BlobRead.Full or BlobRead.Range => (metadata, content),
            BlobRead.Verified => metadata.Blob.Digest
                .ToFin(Fault.Of(DataReason.Unreadable, key))
                .Map(digest => (Metadata: metadata, Content: (Stream)new DigestStream(content, digest.Kind, expected: digest))),
        });

    internal IO<Seq<BlobMeta>> Listed(Page page)
        => Answered(page.Prefix.IfNone(Name), IO.liftAsync(env => EntriesAsync(page).Select(static found => Describe(found).ThrowIfFail())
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

    private IAsyncEnumerable<S3Object> EntriesAsync(Page page)
        => page.Limit.Fold<IAsyncEnumerable<S3Object>>(
            client.Paginators.ListObjectsV2(new ListObjectsV2Request {
                BucketName = Name,
                Prefix = page.Prefix.ValueUnsafe(),
                StartAfter = page.After.ValueUnsafe(),
                MaxKeys = page.Limit.Map(static count => int.Min(count, 1_000)).ToNullable(),
            }).S3Objects,
            static (objects, count) => objects.Take(count));

    private static Fin<BlobMeta> Describe(S3Object held) => ObjectMetadata.Listed(held.Key, held.ETag, held.LastModified, held.Size);

    internal IO<Option<Revision>> Tested(string key, Option<Precondition> when)
        => from held in Head(key, response => ObjectMetadata.Tag(key, response.ETag))
           from valid in IO.lift(when.Traverse(stated => stated.Met(held, key)).As())
           select held;

    internal IO<bool> Delete(string key, Option<Precondition> condition)
        => from allowed in IO.lift(condition.IsNone ? unit : Conditions.Delete)
           from found in Tested(key, condition)
           from deleted in found.Traverse(_ => Remove(key, condition)).As()
           select deleted.IfNone(noneValue: false);

    internal IO<bool> Remove(string key, Option<Precondition> condition)
        => Found(Send(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest { BucketName = Name, Key = key, IfMatch = condition.IfMatch }, token), condition.Refusal))
            .Map(static found => found.IsSome);

    internal IO<Unit> RemoveAll(Seq<string> keys)
        => Bounded(toSeq(keys.Distinct(StringComparer.Ordinal).Chunk(1_000)).Strict(), batch => Removed(batch)
                .Map(static _ => Option<Error>.None).IfFail(static error => IO.pure(Some(error))))
            .Bind(static result => result.Somes().Strict() switch {
                { IsEmpty: true } => IO.pure(unit),
                var failures => IO.fail<Unit>(Error.Many(failures)),
            });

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
            : Read(held.Blob.Key, new BlobRead.Full(), Some(held.Blob.Revision))
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, held.Blob.Key))))
                .Using(opened => Digest(opened.Content, kind, held.Blob.ByteCount),
                    static opened => IO.liftVAsync(() => opened.Content.DisposeAsync().ToUnit()))
                .MapFail(error => DataReason.Conflict.IsCauseOf(error) ? Fault.Of(DataReason.Corrupt, held.Blob.Key, inner: error) : error)
                .Map(digest => held with { Digests = held.Digests.Add(kind, digest) });

    internal static IO<ContentDigest> Digest(Stream content, DigestKind kind, long length)
        => (from hashing in use(() => new DigestStream(content, kind, leaveOpen: true))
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

    internal IO<Unit> Open()
        => (address.Conditions switch {
            S3Conditions.Assumed => IO.pure<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)>((unit, unit, unit)),
            S3Conditions.Verified => IO.lift(static () => $"probe-{Guid.CreateVersion7():N}").Bind(Probe),
        })
            .Bind(conditions => IO.lift(() => Conditions = conditions).Map(static _ => unit));

    private IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete)> Probe(string probe) {
        S3Upload create = new(this, probe, UploadBody.Of(ReadOnlyMemory<byte>.Empty), new BlobHeaders(), HashMap<DigestKind, ContentDigest>(), WriteConditions.Absent);
        return (
            from stale in IO.lift(Revision.From("\"0\"").Map<Precondition>(static revision => new Precondition.Matching(revision)))
            let replace = create with { When = Some(stale) }
            let fallback = (create with { When = None }).Whole().Map(static _ => false)
            from ready in create.Whole().Map(static _ => true) | @catch(DataReason.Unsupported.IsCauseOf, _ => fallback)
            from absent in ready ? Refused(create.Whole(), DataReason.Taken) : IO.pure(value: false)
            from matching in Refused(replace.Whole(), DataReason.Conflict)
            from deletion in Refused(Remove(probe, Some(stale)), DataReason.Conflict)
            select (
                Create: Fault.Unless(absent, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfNoneMatch))),
                Replace: Fault.Unless(matching, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Put, Header: nameof(PutObjectRequest.IfMatch))),
                Delete: Fault.Unless(deletion, DataReason.Unsupported, (Name, address.Endpoint, HttpMethod.Delete, Header: nameof(DeleteObjectRequest.IfMatch)))))
            .Ensuring(Remove(probe, None).IfFail(Fail: false));
    }

    private static IO<bool> Refused<T>(IO<T> request, DataReason expected)
        => request.Map(static _ => false)
            | @catch(expected.IsCauseOf, static _ => IO.pure(value: true))
            | @catch(DataReason.Unsupported.IsCauseOf, static _ => IO.pure(value: false));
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

    protected override void Dispose(bool disposing) {
        using IDisposable? owned = disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? response : null;
        base.Dispose(disposing);
    }

    private int Consumed(int count) {
        _remaining = (count, _remaining) switch {
            (0, not 0) => Fault.Of(DataReason.Corrupt, (Key: key, Expected: Length, Actual: Position)).Throw<long>(),
            (var read, var remaining) when read > remaining => Fault.Of(DataReason.Corrupt, (Key: key, Expected: Length, Actual: Position + read)).Throw<long>(),
            (var read, var remaining) => remaining - read,
        };
        return count;
    }
}
