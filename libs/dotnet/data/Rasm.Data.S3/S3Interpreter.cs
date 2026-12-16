using System.Collections.Generic;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Threading.Tasks.Dataflow;
using Amazon.Runtime;
using Amazon.Runtime.Internal.Util;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
using Rasm.Data.Files;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WriteCondition(string? IfMatch, string? IfNoneMatch, DataReason Refusal) {
    internal static WriteCondition Unconditional { get; } = new(IfMatch: null, IfNoneMatch: null, DataReason.PreconditionFailed);

    internal static WriteCondition Absent { get; } = new(IfMatch: null, IfNoneMatch: "*", DataReason.Taken);

    internal static WriteCondition Matching(Revision revision) => new(revision.To(), IfNoneMatch: null, DataReason.Conflict);

    internal Fin<Unit> Admits(string key, Option<Revision> held)
        => Fault.Unless(held.Match(Some: found => IfNoneMatch is null && (IfMatch is null || string.Equals(IfMatch, found.To(), StringComparison.Ordinal)), None: () => IfMatch is null), Refusal, key);

    internal static Fin<WriteCondition> From(Option<Precondition> when)
        => when
            .Map(static Fin<WriteCondition> (held) => held switch {
                Precondition.Absent => Absent,
                Precondition.Matching { Revision: var revision } => Matching(revision),
                Precondition.Exists or Precondition.AtVersion => Fault.Of(DataReason.Unsupported, held),
            })
            .IfNone(Unconditional);
}

internal sealed record ObjectMetadata(BlobMeta Blob, HashMap<DigestKind, ContentDigest> Digests) {
    private const string DigestPrefix = "digest-";

    internal bool Holds(ContentDigest digest) => Digests.Find(digest.Kind) == Some(digest);

    internal static string Name(DigestKind kind) => DigestPrefix + kind.Key;

    internal static Fin<Unit> Accepts(BlobHeaders headers)
        => Fault.Unless(
            (headers.ContentType.ToSeq() + headers.ContentEncoding.ToSeq() + toSeq(headers.Metadata.Values))
                    .ForAll(static text => !text.AsSpan().ContainsAnyExceptInRange(' ', '~'))
                && toSeq(headers.Metadata.Keys).ForAll(static name => NameValueHeaderValue.TryParse(name, out NameValueHeaderValue? token)
                    && token.Value is null
                    && string.Equals(token.Name, name, StringComparison.Ordinal)
                    && !name.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase)),
            DataReason.Invalid,
            headers);

    internal static Fin<Revision> Tag(string key, string? etag) => Optional(etag).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(Revision)))).Bind(Revision.From);

    internal static Fin<ObjectMetadata> From(string key, string? etag, DateTime? modified, long byteCount, HeadersCollection headers, MetadataCollection metadata)
        => (Tag(key, etag),
                Optional(modified).ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.UpdatedAt)))),
                Fault.Unless(byteCount >= 0, DataReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.ByteCount))),
                toSeq(DigestKind.Items)
                    .Choose(kind => Optional(metadata[Name(kind)]).Map(text => (Kind: kind, Text: text)))
                    .Traverse(entry => (ContentDigest.TryParse(entry.Text, CultureInfo.InvariantCulture, out ContentDigest? digest) ? Some(digest) : None)
                        .Filter(held => held.Kind == entry.Kind)
                        .ToFin(Fault.Of(DataReason.Corrupt, (Key: key, entry.Kind, entry.Text))))
                    .As())
            .Apply((revision, at, _, digests) => new ObjectMetadata(
                new BlobMeta(
                    key,
                    byteCount,
                    digests.Find(digest => key.EndsWith(digest.Hex, StringComparison.Ordinal)) || digests.Head,
                    revision,
                    at.ToUniversalTime().ToInstant(),
                    new BlobHeaders(
                        Optional(headers.ContentType),
                        Optional(headers.ContentEncoding),
                        toMap(toSeq(metadata.Keys)
                            .Map(name => (Name: name["x-amz-meta-".Length..], Value: metadata[name]))
                            .Filter(static entry => !entry.Name.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase))))),
                toHashMap(digests.Map(static digest => (digest.Kind, digest)))))
            .As();
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class S3Interpreter(IO<Instant> now, S3Address address, Protocol protocol, AmazonS3Client client, TransferUtilityConfig config) : StoreInterpreter(now) {

    // --- [REQUESTS]

    private readonly AmazonS3Client _client = client;
    private readonly TransferUtility _transfers = new(client, config);
    private readonly int _width = config.ConcurrentServiceRequests;

    internal string Bucket { get; } = address.Bucket;

    internal long PartSize { get; } = config.MinSizeBeforePartUpload;

    internal (ResponseChecksumValidation Validation, ChecksumAlgorithm? Algorithm, ChecksumType? Type) Integrity { get; } = address.Integrity;

    public override ValueTask DisposeAsync() {
        _transfers.Dispose();
        _client.Dispose();
        return base.DisposeAsync();
    }

    internal IO<TResponse> Send<TResponse>(string subject, Func<AmazonS3Client, CancellationToken, Task<TResponse>> request, Option<DataReason> refusal = default)
        => Answered(subject, IO.liftAsync(env => request(_client, env.Token)), refusal);

    internal IO<Seq<T>> Pages<T>(string subject, Func<IS3PaginatorFactory, IAsyncEnumerable<T>> list)
        => Send(subject, (s3, token) => list(s3.Paginators).ToArrayAsync(token).AsTask()).Map(static rows => toSeq(rows));

    internal IO<Seq<TResult>> Bounded<TItem, TResult>(Seq<TItem> items, Func<TItem, IO<TResult>> step)
        => IO.liftAsync(async env => {
            TransformBlock<TItem, TResult> steps = new(
                item => step(item).RunAsync(env).AsTask(),
                new ExecutionDataflowBlockOptions { MaxDegreeOfParallelism = _width, CancellationToken = env.Token });
            _ = items.Iter(item => ignore(steps.Post(item)));
            steps.Complete();
            TResult[] results = await steps.ReceiveAllAsync(CancellationToken.None).ToArrayAsync(CancellationToken.None).ConfigureAwait(false);
            await steps.Completion.ConfigureAwait(false);
            return toSeq(results);
        });

    // --- [FAILURES]

    internal static IO<Option<T>> Found<T>(IO<T> sent) => sent.Map(static held => Some(held)) | @catch(DataReason.NotFound.IsCauseOf, static _ => IO.pure(Option<T>.None));

    internal static IO<T> Answered<T>(object subject, IO<T> effect, Option<DataReason> refusal = default)
        => effect.MapFail(error => error.Exception
            .Bind(thrown => Reason(thrown, refusal.IfNone(DataReason.PreconditionFailed)))
            .Map<Error>(reason => Fault.Of(reason, subject, inner: error))
            .IfNone(error));

    private static Option<DataReason> Reason(Exception thrown, DataReason refusal)
        => thrown switch {
            OperationCanceledException => None,
            AmazonUnmarshallingException => DataReason.Unreadable,
            AmazonServiceException { ErrorCode: "RequestTimeout" or "RequestTimeTooSkewed" } => DataReason.Unavailable,
            AmazonServiceException { ErrorCode: "SlowDown" } or AmazonServiceException { StatusCode: HttpStatusCode.TooManyRequests } => DataReason.Throttled,
            AmazonServiceException { ErrorCode: "BadDigest" or "InvalidDigest" or "XAmzContentSHA256Mismatch" or "InvalidPart" or "InvalidPartOrder" } => DataReason.Corrupt,
            AmazonServiceException { ErrorCode: "NoSuchBucket" } => DataReason.Invalid,
            AmazonServiceException { StatusCode: HttpStatusCode.NotFound } => DataReason.NotFound,
            AmazonServiceException { StatusCode: HttpStatusCode.PreconditionFailed } => refusal,
            AmazonServiceException { StatusCode: HttpStatusCode.RequestedRangeNotSatisfiable } => DataReason.RangeNotSatisfiable,
            AmazonServiceException { ErrorCode: "ExpiredToken" or "InvalidToken" }
                or AmazonServiceException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } => DataReason.AccessDenied,
            AmazonServiceException { StatusCode: HttpStatusCode.NotImplemented } => DataReason.Unsupported,
            AmazonServiceException { StatusCode: HttpStatusCode.Conflict or >= HttpStatusCode.InternalServerError } => DataReason.Unavailable,
            AmazonServiceException => DataReason.Invalid,
            FileNotFoundException or DirectoryNotFoundException => DataReason.NotFound,
            UnauthorizedAccessException => DataReason.AccessDenied,
            AmazonClientException or HttpRequestException or IOException => DataReason.Unavailable,
            { InnerException: { } cause } => Reason(cause, refusal),
            _ => None,
        };

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => scope switch {
            Scope.Batch => unit,
            Scope.ReadTransaction or Scope.WriteTransaction => base.Accepts(scope),
        };

    internal static Fin<IO<IO<T>>> Plan<T>(Fin<IO<T>> plan) => plan.Map(static effect => effect.Map(static value => IO.pure(value)));

    internal static Fin<string> Key(string key) => Fault.Unless(!string.IsNullOrWhiteSpace(key) && Encoding.UTF8.GetByteCount(key) <= 1024, DataReason.Invalid, key).Map(_ => key);

    // --- [BLOBS]

    protected override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Plan(Key(key).Map(valid => Head(valid).Map(static found => found.Map(static held => held.Blob))));

    protected override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Plan(Key(key).Map(valid => Read(valid, read).Map(static found => found.Map(static opened => (Meta: opened.Metadata.Blob, opened.Content)))));

    protected override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Plan(S3Upload.Write(this, target, source, headers, when));

    protected override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => Plan((Key(key), WriteCondition.From(when).Bind(condition => Fault.Unless(condition.IfNoneMatch is null, DataReason.Invalid, (Key: key, When: when)).Map(_ => condition)))
            .Apply(Delete)
            .As());

    protected override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit)
        => Plan(Fault.Unless(limit.ForAll(static count => count > 0), DataReason.Invalid, (Prefix: prefix, Limit: limit))
            .Map(_ => Keys(prefix, limit).Bind(keys => Bounded(keys, Head)).Map(static found => found.Somes().Map(static held => held.Blob))));

    protected override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Plan((Key(key), Fault.Unless(expiry > NodaTime.Duration.Zero && expiry <= NodaTime.Duration.FromDays(7), DataReason.Invalid, (Key: key, Expiry: expiry)))
            .Apply((valid, _) => Now
                .Bind(at => Send(valid, (s3, _) => s3.GetPreSignedURLAsync(new GetPreSignedUrlRequest {
                    BucketName = Bucket,
                    Key = valid,
                    Verb = method switch {
                        PresignMethod.Get => HttpVerb.GET,
                        PresignMethod.Put => HttpVerb.PUT,
                    },
                    Expires = (at + expiry).ToDateTimeUtc(),
                    Protocol = protocol,
                })))
                .Map(static signed => new Uri(signed, new UriCreationOptions { DangerousDisablePathAndQueryCanonicalization = true })))
            .As());

    // --- [STAGES]

    protected override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Plan(new S3StagedSet(this, stageId, prefix).Prepare(entries));

    protected override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest) => Plan(new S3StagedSet(this, stageId, prefix).Seal(digest));

    protected override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when) => Plan(new S3StagedSet(this, stageId, prefix).Commit(when));

    protected override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Plan(new S3StagedSet(this, stageId, prefix).Discard());

    protected override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when) => Plan(S3StagedSet.Recover(this, prefix, when));

    // --- [OBJECTS]

    internal IO<Option<ObjectMetadata>> Head(string key)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Bucket, Key = key }, token))
            .Bind(response => IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata))));

    internal IO<Option<(ObjectMetadata Metadata, Stream Content)>> Read(string key, BlobRead read)
        => Found((read switch {
            BlobRead.Full or BlobRead.Verified =>
                from response in use(Send(key, (_, token) => _transfers.OpenStreamWithResponseAsync(new TransferUtilityOpenStreamRequest {
                    BucketName = Bucket,
                    Key = key,
                    MultipartDownloadType = MultipartDownloadType.RANGE,
                    PartSize = PartSize,
                    MaxInMemoryParts = _width,
                }, token)))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, response.Headers.ContentLength, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: new ObjectStream(response.ResponseStream, key)),
            BlobRead.Range { Offset: var offset, Length: var length } =>
                from response in use(Send(key, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
                    BucketName = Bucket,
                    Key = key,
                    ByteRange = length
                        .Map(count => new ByteRange(offset, offset + count - 1))
                        .IfNone(() => new ByteRange(string.Create(CultureInfo.InvariantCulture, $"bytes={offset}-"))),
                }, token)))
                from total in IO.lift((ContentRangeHeaderValue.TryParse(response.ContentRange, out ContentRangeHeaderValue? range) ? Optional(range.Length) : None)
                    .ToFin(Fault.Of(DataReason.Unreadable, (Key: key, Missing: nameof(response.ContentRange)))))
                from metadata in IO.lift(ObjectMetadata.From(key, response.ETag, response.LastModified, total, response.Headers, response.Metadata))
                select (Metadata: metadata, Content: new ObjectStream(response.ResponseStream, key)),
        })
            .Bind(opened => IO.lift(Fin<(ObjectMetadata Metadata, Stream Content)> () => read switch {
                BlobRead.Full or BlobRead.Range => (opened.Metadata, opened.Content),
                BlobRead.Verified => opened.Metadata.Blob.Digest
                    .ToFin(Fault.Of(DataReason.Unreadable, key))
                    .Map(digest => (opened.Metadata, (Stream)new DigestStream(opened.Content, digest.Kind, expected: digest))),
            }))
            .BracketFail());

    internal IO<Seq<string>> Keys(Option<string> prefix, Option<int> limit)
        => Pages(prefix.IfNone(Bucket), pages => limit.Fold(
            pages
                .ListObjectsV2(new ListObjectsV2Request {
                    BucketName = Bucket,
                    Prefix = prefix.ValueUnsafe(),
                    MaxKeys = limit.Map(static count => int.Min(count, 1_000)).ToNullable(),
                })
                .S3Objects
                .Select(static held => held.Key),
            static (keys, count) => keys.Take(count)));

    internal IO<Option<Revision>> Tested(string key, WriteCondition when)
        => Found(Send(key, (s3, token) => s3.GetObjectMetadataAsync(new GetObjectMetadataRequest { BucketName = Bucket, Key = key }, token)))
            .Bind(found => IO.lift(found.Traverse(response => ObjectMetadata.Tag(key, response.ETag)).As().Bind(held => when.Admits(key, held).Map(_ => held))));

    internal IO<bool> Delete(string key, WriteCondition when)
        => Tested(key, when).Bind(found => found.Traverse(_ => Remove(key, when)).As()).Map(static deleted => deleted.IfNone(noneValue: false));

    internal IO<bool> Remove(string key, WriteCondition when)
        => Found(Send(key, (s3, token) => s3.DeleteObjectAsync(new DeleteObjectRequest { BucketName = Bucket, Key = key, IfMatch = when.IfMatch }, token), when.Refusal))
            .Map(static found => found.IsSome);

    // --- [DIGESTS]

    internal IO<ObjectMetadata> Digested(ObjectMetadata held)
        => toSeq(DigestKind.Items).Filter(kind => !held.Digests.ContainsKey(kind)) switch {
            { IsEmpty: true } => IO.pure(held),
            var lacking => (
                from found in Read(held.Blob.Key, new BlobRead.Full())
                from opened in IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, held.Blob.Key)))
                from content in use(() => opened.Content)
                from same in IO.lift(Fault.Unless(opened.Metadata.Blob.Revision == held.Blob.Revision, DataReason.Corrupt, held.Blob.Key))
                from digests in Digests(content, lacking)
                select held with { Digests = held.Digests + digests }).Bracket(),
        };

    internal static IO<HashMap<DigestKind, ContentDigest>> Digests(Stream content, Seq<DigestKind> kinds)
        => from layers in IO.lift(() => kinds.Fold(
               Seq<DigestStream>(),
               (held, kind) => held.Add(new DigestStream(held.Last.Map<Stream>(static layer => layer).IfNone(content), kind))))
           from outer in use(() => layers.Last.Map<Stream>(static layer => layer).IfNone(content))
           from copied in IO.liftAsync(env => outer.CopyToAsync(Stream.Null, env.Token).ToUnit())
           select toHashMap(layers.Map(static layer => layer.Digest).Map(static digest => (digest.Kind, digest)));

    // --- [UPLOADS]

    internal IO<Seq<MultipartUpload>> Uploads(Option<string> prefix)
        => Pages(prefix.IfNone(Bucket), pages => pages.ListMultipartUploads(new ListMultipartUploadsRequest { BucketName = Bucket, Prefix = prefix.ValueUnsafe() }).Uploads);

    internal IO<Unit> Abort(string key, string uploadId)
        => Found(Send(uploadId, (s3, token) => s3.AbortMultipartUploadAsync(new AbortMultipartUploadRequest { BucketName = Bucket, Key = key, UploadId = uploadId }, token)))
            .Map(static _ => unit);
}

file sealed class ObjectStream(Stream content, string key) : WrapperStream(content) {
    public override int Read(byte[] buffer, int offset, int count) => S3Interpreter.Answered(key, IO.lift(() => BaseStream.Read(buffer, offset, count))).Run();

    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => S3Interpreter.Answered(key, IO.liftVAsync(env => BaseStream.ReadAsync(buffer, env.Token))).RunAsync(cancellationToken);

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
}
