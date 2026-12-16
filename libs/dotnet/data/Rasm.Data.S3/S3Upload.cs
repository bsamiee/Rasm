using System.Net.Mime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Util;
using CommunityToolkit.HighPerformance;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, Func<long, IO<Stream>> Open) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static UploadBody Of(ReadOnlyMemory<byte> data) => new Local(data.Length, offset => use(() => data[(int)offset..].AsStream()));
}

internal sealed record S3Upload(S3Interpreter Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests, WriteCondition When) {

    // --- [PARTS]

    private bool Single
        => Body.Length <= Body switch {
            UploadBody.Local => Store.PartSize,
            UploadBody.Stored => 5L << 30,
        };

    private Seq<(int Number, long Offset, long Length)> Parts {
        get {
            const long Maximum = 10_000;
            long size = long.Max(Store.PartSize, (Body.Length + Maximum - 1) / Maximum);
            return toSeq(Enumerable.Sequence(0L, Body.Length - 1, size))
                .Map((offset, index) => (Number: index + 1, Offset: offset, Length: long.Min(size, Body.Length - offset)))
                .Strict();
        }
    }

    // --- [REQUESTS]

    private string ContentType => Headers.ContentType.IfNone(() => AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(Key)));

    private TRequest Stamped<TRequest>(TRequest request, Func<TRequest, MetadataCollection> metadata)
        => Headers.Metadata
            .AddOrUpdateRange(Digests.Values.Map(static digest => (ObjectMetadata.Name(digest.Kind), digest.ToValue())))
            .Iter((name, value) => metadata(request).Add(name, value))
            .Return(request);

    private IO<Revision> Whole()
        => (Body switch {
            UploadBody.Local { Open: var open } => open(0)
                .Bind(content => Store.Send(Key, (s3, token) => s3.PutObjectAsync(Stamped(new PutObjectRequest {
                    BucketName = Store.Bucket,
                    Key = Key,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Integrity.Algorithm,
                    IfMatch = When.IfMatch,
                    IfNoneMatch = When.IfNoneMatch,
                    ContentType = ContentType,
                    Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
                }, static request => request.Metadata), token), When.Refusal))
                .Map(static response => response.ETag)
                .Bracket(),
            UploadBody.Stored { Source: var source } => Store
                .Send(Key, (s3, token) => s3.CopyObjectAsync(Stamped(new CopyObjectRequest {
                    SourceBucket = Store.Bucket,
                    SourceKey = source.Blob.Key,
                    DestinationBucket = Store.Bucket,
                    DestinationKey = Key,
                    ETagToMatch = source.Blob.Revision.To(),
                    MetadataDirective = S3MetadataDirective.REPLACE,
                    ContentType = ContentType,
                    ContentEncoding = Headers.ContentEncoding.ValueUnsafe(),
                    IfMatch = When.IfMatch,
                    IfNoneMatch = When.IfNoneMatch,
                    Headers = {
                        ["cf-copy-destination-if-match"] = When.IfMatch,
                        ["cf-copy-destination-if-none-match"] = When.IfNoneMatch,
                    },
                }, static request => request.Metadata), token), When.Refusal)
                .Map(static response => response.ETag)
                | @catch(
                    When.Refusal.IsCauseOf,
                    error => Store.Head(source.Blob.Key).Bind(again => IO.fail<string>(again.Exists(held => held.Blob.Revision == source.Blob.Revision)
                        ? error
                        : Fault.Of(DataReason.Corrupt, source.Blob.Key, inner: error)))),
        })
            .Bind(etag => IO.lift(ObjectMetadata.Tag(Key, etag)));

    private IO<(string UploadId, HashMap<int, PartDetail> Held)> Initiated()
        => Store
            .Send(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Bucket,
                Key = Key,
                ChecksumAlgorithm = Store.Integrity.Algorithm,
                ChecksumType = Store.Integrity.Type,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Map(static response => (response.UploadId, Held: HashMap<int, PartDetail>()));

    private IO<PartETag> Part(string uploadId, (int Number, long Offset, long Length) part)
        => Body switch {
            UploadBody.Local { Open: var open } => open(part.Offset)
                .Bind(content => Store.Send(Key, (s3, token) => s3.UploadPartAsync(new UploadPartRequest {
                    BucketName = Store.Bucket,
                    Key = Key,
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    PartSize = part.Length,
                    IsLastPart = part.Offset + part.Length == Body.Length,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Integrity.Algorithm,
                }, token)))
                .Map(static response => new PartETag(response, copyChecksums: true))
                .Bracket(),
            UploadBody.Stored { Source: var source } => Store
                .Send(source.Blob.Key, (s3, token) => s3.CopyPartAsync(new CopyPartRequest {
                    SourceBucket = Store.Bucket,
                    SourceKey = source.Blob.Key,
                    DestinationBucket = Store.Bucket,
                    DestinationKey = Key,
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    FirstByte = part.Offset,
                    LastByte = part.Offset + part.Length - 1,
                    ETagToMatch = [source.Blob.Revision.To()],
                }, token), DataReason.Corrupt)
                .Map(static response => new PartETag(response, copyChecksums: true)),
        };

    private IO<Revision> Parted((string UploadId, HashMap<int, PartDetail> Held) upload)
        => from sent in Store.Bounded(Parts.Filter(part => !upload.Held.ContainsKey(part.Number)), part => Part(upload.UploadId, part))
           from completed in Store.Send(Key, (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
               BucketName = Store.Bucket,
               Key = Key,
               UploadId = upload.UploadId,
               PartETags = [.. upload.Held.Values, .. sent],
               MpuObjectSize = Body.Length,
               IfMatch = When.IfMatch,
               IfNoneMatch = When.IfNoneMatch,
           }, token), When.Refusal)
           from revision in IO.lift(ObjectMetadata.Tag(Key, completed.ETag))
           select revision;

    // --- [NAMED]

    internal IO<Revision> Sent()
        => unless(When is { IfMatch: null, IfNoneMatch: null }, Store.Tested(Key, When).Map(static _ => unit))
            .As()
            .Bind(_ => Single
                ? Whole()
                : use(Initiated(), upload => Store.Abort(Key, upload.UploadId).IfFail(unit)).Bind(Parted).BracketFail());

    private IO<WriteOutcome<FileReceipt>> Named() => Sent().Map(revision => Outcome(Digests[DigestKind.Xxh128], revision, deduplicated: false));

    // --- [CONTENT_ADDRESSED]

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => Present(digest).Bind(IO<WriteOutcome<FileReceipt>> (Option<WriteOutcome<FileReceipt>> present) => present.Match(
            Some: static held => IO.pure(held),
            None: IO<WriteOutcome<FileReceipt>> () => (Single
                    ? Whole()
                    : IO.token
                        .Bind(token => use(Resumed(), held => when(token.IsCancellationRequested, Store.Abort(Key, held.UploadId).IfFail(unit)).As()))
                        .Bind(IO<Revision> (upload) => Parted(upload) | @catch(
                            static error => DataReason.Taken.IsCauseOf(error),
                            error => Store.Abort(Key, upload.UploadId).MapFail(refused => error + refused).Bind(_ => IO.fail<Revision>(error))))
                        .BracketFail())
                .Map(revision => Outcome(digest, revision, deduplicated: false))
                | @catch(
                    static error => DataReason.Taken.IsCauseOf(error) || DataReason.NotFound.IsCauseOf(error),
                    error => Present(digest).Bind(raced => IO.lift(raced.ToFin(Fault.Of(DataReason.PreconditionFailed, Key, inner: error)))))));

    private IO<Option<WriteOutcome<FileReceipt>>> Present(ContentDigest digest)
        => Store.Head(Key).Bind(found => IO.lift(found
            .Traverse(held => Fault
                .Unless(held.Blob.ByteCount == Body.Length && held.Digests.Find(digest.Kind).ForAll(entry => entry == digest), DataReason.Corrupt, Key)
                .Map(_ => Outcome(digest, held.Blob.Revision, deduplicated: true)))
            .As()));

    private IO<(string UploadId, HashMap<int, PartDetail> Held)> Resumed()
        => from pending in Store.Uploads(Key)
           let keyed = pending.Filter(upload => string.Equals(upload.Key, Key, StringComparison.Ordinal))
           from stale in keyed.Filter(upload => upload.ChecksumAlgorithm != Store.Integrity.Algorithm).MapM(upload => Store.Abort(Key, upload.UploadId))
           from found in Optional(keyed.Filter(upload => upload.ChecksumAlgorithm == Store.Integrity.Algorithm).MaxBy(static upload => upload.Initiated))
               .Traverse(upload => S3Interpreter
                   .Found(Store.Pages(
                       upload.UploadId,
                       pages => pages.ListParts(new ListPartsRequest { BucketName = Store.Bucket, Key = Key, UploadId = upload.UploadId }).Parts))
                   .Map(listed => listed.Map(parts => (upload.UploadId, Parts: parts))))
               .As()
           let expected = toHashSet(Parts.Map(static part => (part.Number, part.Length)))
           from upload in found.Flatten().Match(
               Some: held => IO.pure((
                   held.UploadId,
                   Held: toHashMap(held.Parts.Choose(part => part is { PartNumber: { } number, Size: { } size } && expected.Contains((number, size))
                       ? Some((number, part))
                       : None)))),
               None: Initiated)
           select upload;

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision, bool deduplicated)
        => new(new FileReceipt(Key, Body.Length, digest, Revision: revision), deduplicated);

    // --- [WRITES]

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(S3Interpreter store, BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => (target switch {
            BlobTarget.Named { Key: var key } => (S3Interpreter.Key(key), WriteCondition.From(when))
                .Apply(Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> (valid, condition) => (body, effective, digests)
                    => new S3Upload(store, valid, body, effective, digests, condition).Named())
                .As(),
            BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => (
                    S3Interpreter.Key(prefix),
                    Fault.Unless(when.IsNone, DataReason.Invalid, (Target: target, When: when)))
                .Apply(Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> (root, _) => (body, effective, digests) => IO
                    .lift(S3Interpreter.Key($"{root.TrimEnd('/')}/{digests[kind].Hex}"))
                    .Bind(key => new S3Upload(store, key, body, effective, digests, WriteCondition.Absent).Shared(digests[kind])))
                .As(),
        },
                source switch {
                    BlobSource.Stored { Key: var key } => S3Interpreter.Key(key).Map(static _ => unit),
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File => unit,
                },
                ObjectMetadata.Accepts(headers))
            .Apply((sent, _, _) => Sourced(store, source, headers, sent))
            .As();

    private static IO<WriteOutcome<FileReceipt>> Sourced(S3Interpreter store, BlobSource source, BlobHeaders headers,
        Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> sent)
        => source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => toHashMap(toSeq(DigestKind.Items).Map(kind => (kind, ContentDigest.Compute(kind, data.Span)))))
                .Bind(digests => sent(UploadBody.Of(data), headers, digests)),
            BlobSource.File { Path: var path } => (
                from before in Stat(path)
                from content in Opened(path, 0)
                from digests in S3Interpreter.Answered(path, S3Interpreter.Digests(content, toSeq(DigestKind.Items)))
                from outcome in sent(
                    new UploadBody.Local(before.Length, offset => Opened(path, offset)),
                    headers with {
                        ContentType = headers.ContentType
                            || Some(AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(path.To()))).Filter(static type => type is not MediaTypeNames.Application.Octet),
                    },
                    digests)
                from after in Stat(path)
                from settled in (after == before, outcome) switch {
                    (true, _) => IO.pure(unit),
                    (false, { Deduplicated: true }) => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path)),
                    (false, { Value: var receipt }) => store
                        .Delete(receipt.Key, receipt.Revision.Map(WriteCondition.Matching).IfNone(WriteCondition.Unconditional))
                        .MapFail(refused => Fault.Of(DataReason.Corrupt, path) + refused)
                        .Bind(_ => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path))),
                }
                select outcome).Bracket(),
            BlobSource.Writer { Encode: var encode } => (
                from path in use(
                    IO.lift(static () => FilePath.From(Path.Join(Path.GetTempPath(), Path.GetRandomFileName()))),
                    static path => IO.lift(() => File.Delete(path)))
                from encoded in S3Interpreter.Answered(path, use(() => new FileStream(path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.Write, Options = FileOptions.Asynchronous,
                })).Bind(encode).Bracket())
                from outcome in Sourced(store, new BlobSource.File(path), headers, sent)
                select outcome).Bracket(),
            BlobSource.Stored { Key: var key } => store.Head(key)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                .Bind(store.Digested)
                .Bind(held => sent(
                    new UploadBody.Stored(held),
                    new BlobHeaders(
                        headers.ContentType | held.Blob.Headers.ContentType,
                        headers.ContentEncoding | held.Blob.Headers.ContentEncoding,
                        held.Blob.Headers.Metadata
                            .Filter((name, _) => !headers.Metadata.Keys.Exists(stated => string.Equals(stated, name, StringComparison.OrdinalIgnoreCase)))
                            .AddOrUpdateRange(headers.Metadata.Pairs)),
                    held.Digests)),
        };

    private static IO<Stream> Opened(FilePath path, long offset)
        => use(S3Interpreter.Answered(path, IO.lift(Stream () => new FileStream(path, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan }) {
            Position = offset,
        })));

    private static IO<(long Length, DateTime Written)> Stat(FilePath path)
        => S3Interpreter.Answered(path, IO.lift(() => (new FileInfo(path).Length, Written: File.GetLastWriteTimeUtc(path))));
}
