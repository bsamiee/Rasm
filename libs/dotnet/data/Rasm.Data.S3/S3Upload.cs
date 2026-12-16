using System.Text;
using Rasm.Data.Files;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record File(FilePath Path, long Length) : UploadBody(Length);

    internal sealed record Bytes(ReadOnlyMemory<byte> Data) : UploadBody(Data.Length);

    internal sealed record Stored(BlobMeta Source) : UploadBody(Source.ByteCount);
}

internal sealed record S3Upload(S3Interpreter Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests, Option<Precondition> When) {

    // --- [HEADERS]

    private string ContentType => Headers.ContentType.IfNone(() => AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(Key)));

    private TRequest Stamp<TRequest>(TRequest request, Func<TRequest, MetadataCollection> metadata)
        => Headers.Metadata
            .AddOrUpdateRange(Digests.Values.Map(static digest => (S3Interpreter.MetadataName(digest.Kind), digest.Hex)))
            .Iter((name, value) => metadata(request).Add(name, value))
            .Return(request);

    // --- [PARTS]

    private long Limit
        => Body switch {
            UploadBody.File or UploadBody.Bytes => Store.PartSize,
            UploadBody.Stored => 5L << 30,
        };

    private Seq<(int Number, long Offset, long Length)> Parts {
        get {
            const long maximum = 10_000;
            long size = long.Max(Store.PartSize, (Body.Length + maximum - 1) / maximum);
            return toSeq(Enumerable.Sequence(0L, Body.Length - 1, size))
                .Map((offset, index) => (Number: index + 1, Offset: offset, Length: long.Min(size, Body.Length - offset)))
                .Strict();
        }
    }

    // --- [REQUESTS]

    internal IO<Revision> Send(Option<(string UploadId, Seq<PartDetail> Held)> resumed)
        => ((Body, S3Interpreter.Conditions(When).IfNoneMatch) switch {
            (UploadBody.Stored, not null) => Store.Head(Key).Bind(found => IO.lift(Fault.Unless(found.IsNone, DataReason.Taken, Key))),
            (UploadBody.Stored, null) or (UploadBody.File or UploadBody.Bytes, _) => IO.pure(unit),
        })
            .Bind(_ => (Body, Body.Length <= Limit) switch {
                (UploadBody.File { Path: var path }, true) => Put(path, content: null),
                (UploadBody.Bytes { Data: var data }, true) => Put(path: null, data.AsStream()),
                (UploadBody.Stored { Source: var source }, true) => Store.Send(
                        (s3, token) => s3.CopyObjectAsync(Stamp(new CopyObjectRequest {
                            SourceBucket = Store.Bucket,
                            SourceKey = source.Key,
                            DestinationBucket = Store.Bucket,
                            DestinationKey = Key,
                            ETagToMatch = source.Revision.To(),
                            MetadataDirective = S3MetadataDirective.REPLACE,
                            ContentType = ContentType,
                            ContentEncoding = Headers.ContentEncoding.ValueUnsafe(),
                            IfMatch = S3Interpreter.Conditions(When).IfMatch,
                            IfNoneMatch = S3Interpreter.Conditions(When).IfNoneMatch,
                            Headers = {
                                ["cf-copy-destination-if-match"] = S3Interpreter.Conditions(When).IfMatch,
                                ["cf-copy-destination-if-none-match"] = S3Interpreter.Conditions(When).IfNoneMatch,
                            },
                        }, static request => request.Metadata), token),
                        Key,
                        When)
                    .Map(static response => response.ETag),
                (UploadBody.File or UploadBody.Bytes or UploadBody.Stored, false) =>
                    from started in resumed.Match(
                        Some: static held => IO.pure(held),
                        None: () => Store.Send(
                                (s3, token) => s3.InitiateMultipartUploadAsync(Stamp(new InitiateMultipartUploadRequest {
                                    BucketName = Store.Bucket,
                                    Key = Key,
                                    ChecksumAlgorithm = Store.Algorithm.ValueUnsafe(),
                                    ChecksumType = Store.Algorithm.Map(static _ => ChecksumType.FULL_OBJECT).ValueUnsafe(),
                                    ContentType = ContentType,
                                    Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
                                }, static request => request.Metadata), token),
                                Key,
                                When)
                            .Map(static response => (response.UploadId, Held: Seq<PartDetail>())))
                    let held = toHashSet(started.Held.Choose(static part => Optional(part.PartNumber)))
                    from sent in Store.Bounded(Parts.Filter(part => !held.Contains(part.Number)), part => Body switch {
                        UploadBody.File { Path: var path } => Upload(started.UploadId, part, path, content: null),
                        UploadBody.Bytes { Data: var data } => Upload(started.UploadId, part, path: null, data.Slice((int)part.Offset, (int)part.Length).AsStream()),
                        UploadBody.Stored { Source: var source } => Store.Send(
                                (s3, token) => s3.CopyPartAsync(new CopyPartRequest {
                                    SourceBucket = Store.Bucket,
                                    SourceKey = source.Key,
                                    DestinationBucket = Store.Bucket,
                                    DestinationKey = Key,
                                    UploadId = started.UploadId,
                                    PartNumber = part.Number,
                                    FirstByte = part.Offset,
                                    LastByte = part.Offset + part.Length - 1,
                                    ETagToMatch = [source.Revision.To()],
                                }, token),
                                Key,
                                When)
                            .Map(static response => new PartETag(response, copyChecksums: true)),
                    })
                    from completed in Store.Send(
                            (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
                                BucketName = Store.Bucket,
                                Key = Key,
                                UploadId = started.UploadId,
                                PartETags = [.. started.Held, .. sent],
                                MpuObjectSize = Body.Length,
                                ChecksumType = Store.Algorithm.Map(static _ => ChecksumType.FULL_OBJECT).ValueUnsafe(),
                                IfMatch = S3Interpreter.Conditions(When).IfMatch,
                                IfNoneMatch = S3Interpreter.Conditions(When).IfNoneMatch,
                            }, token),
                            Key,
                            When)
                        | @catch(
                            static error => S3Interpreter.Reasoned(error, DataReason.Taken, DataReason.Conflict, DataReason.PreconditionFailed),
                            error => Abort(Store, Key, started.UploadId).MapFail(refused => error + refused).Bind(_ => IO.fail<CompleteMultipartUploadResponse>(error)))
                    select completed.ETag,
            })
            .Bind(etag => IO.lift(S3Interpreter.Etag(Key, etag)));

    private IO<string> Put(string? path, Stream? content)
        => Store.Send(
                (s3, token) => s3.PutObjectAsync(Stamp(new PutObjectRequest {
                    BucketName = Store.Bucket,
                    Key = Key,
                    FilePath = path,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Algorithm.ValueUnsafe(),
                    IfMatch = S3Interpreter.Conditions(When).IfMatch,
                    IfNoneMatch = S3Interpreter.Conditions(When).IfNoneMatch,
                    ContentType = ContentType,
                    Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
                }, static request => request.Metadata), token),
                Key,
                When)
            .Map(static response => response.ETag);

    private IO<PartETag> Upload(string uploadId, (int Number, long Offset, long Length) part, string? path, Stream? content)
        => Store.Send(
                (s3, token) => s3.UploadPartAsync(new UploadPartRequest {
                    BucketName = Store.Bucket,
                    Key = Key,
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    PartSize = part.Length,
                    IsLastPart = part.Offset + part.Length == Body.Length,
                    FilePath = path,
                    FilePosition = part.Offset,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Algorithm.ValueUnsafe(),
                }, token),
                Key,
                When)
            .Map(static response => new PartETag(response, copyChecksums: true));

    internal static IO<Seq<MultipartUpload>> Pending(S3Interpreter store, Option<string> prefix)
        => store.Pages(
            pages => pages.ListMultipartUploads(new ListMultipartUploadsRequest { BucketName = store.Bucket, Prefix = prefix.ValueUnsafe() }).Uploads,
            prefix.IfNone(store.Bucket));

    internal static IO<Unit> Abort(S3Interpreter store, string key, string uploadId)
        => S3Interpreter
            .Found(store.Send(
                (s3, token) => s3.AbortMultipartUploadAsync(new AbortMultipartUploadRequest { BucketName = store.Bucket, Key = key, UploadId = uploadId }, token),
                uploadId))
            .Map(static _ => unit);

    // --- [WRITES]

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(S3Interpreter store, BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => (target switch {
            BlobTarget.Named { Key: var key } => (S3Interpreter.Key(key), S3Interpreter.Accepts(Mutation.Named, when)).Apply(static (_, _) => unit).As(),
            BlobTarget.ContentAddressed { Prefix: var prefix }
                => (S3Interpreter.Key(prefix), S3Interpreter.Accepts(Mutation.ContentAddressed, when)).Apply(static (_, _) => unit).As(),
        },
                source switch {
                    BlobSource.Stored { Key: var key } => S3Interpreter.Key(key).Map(static _ => unit),
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File => unit,
                },
                Fault.Unless(
                    (headers.ContentType.ToSeq() + headers.ContentEncoding.ToSeq())
                        .Concat(headers.Metadata.Keys)
                        .Concat(headers.Metadata.Values)
                        .ForAll(static text => Ascii.IsValid(text))
                        && !headers.Metadata.Keys.Exists(static name => name.StartsWith(S3Interpreter.DigestPrefix, StringComparison.OrdinalIgnoreCase)),
                    DataReason.Invalid,
                    headers))
            .Apply(IO<WriteOutcome<FileReceipt>> (_, _, _) => Sourced(store, source, headers, (body, digests, stamped) => IO
                .lift(digests
                    .Find(target switch {
                        BlobTarget.Named => DigestKind.Xxh128,
                        BlobTarget.ContentAddressed { Digest: var kind } => kind,
                    })
                    .ToFin(Fault.Of(DataReason.Unreadable, target)))
                .Bind(IO<WriteOutcome<FileReceipt>> (digest) => target switch {
                    BlobTarget.Named { Key: var key } => new S3Upload(store, key, body, stamped, digests, when).Created(digest, None),
                    BlobTarget.ContentAddressed { Prefix: var prefix } => IO
                        .lift(S3Interpreter.Key($"{prefix.TrimEnd('/')}/{digest.Hex}"))
                        .Bind(key => new S3Upload(store, key, body, stamped, digests, new Precondition.Absent()).Shared(digest)),
                })))
            .As();

    private static IO<WriteOutcome<FileReceipt>> Sourced(S3Interpreter store, BlobSource source, BlobHeaders headers,
        Func<UploadBody, HashMap<DigestKind, ContentDigest>, BlobHeaders, IO<WriteOutcome<FileReceipt>>> sent)
        => source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => toHashMap(toSeq(DigestKind.Items).Map(kind => (kind, ContentDigest.Compute(kind, data.Span)))))
                .Bind(digests => sent(new UploadBody.Bytes(data), digests, headers)),
            BlobSource.File { Path: var path } => (
                from stamp in Stamped(path)
                from content in S3Interpreter.Answered(
                    use(() => new FileStream(path, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan })),
                    path)
                from digests in S3Interpreter.Digests(content, toSeq(DigestKind.Items))
                from outcome in sent(new UploadBody.File(path, stamp.Length), digests, headers)
                from again in Stamped(path)
                from settled in (again == stamp, outcome.Deduplicated) switch {
                    (true, _) => IO.pure(unit),
                    (false, true) => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path)),
                    (false, false) => store
                        .Delete(outcome.Value.Key, outcome.Value.Revision.Map<Precondition>(static held => new Precondition.Matching(held)))
                        .MapFail(refused => Fault.Of(DataReason.Corrupt, path) + refused)
                        .Bind(_ => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path))),
                }
                select outcome).Bracket(),
            BlobSource.Writer { Encode: var encode } => IO.lift(static () => FilePath.From(Path.Join(Path.GetTempPath(), Path.GetRandomFileName()))).Bracket(
                Use: path => use(() => new FileStream(path, new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Options = FileOptions.Asynchronous }))
                    .Bind(content => encode(content))
                    .Bracket()
                    .Bind(_ => Sourced(store, new BlobSource.File(path), headers, sent)),
                Fin: static path => IO.lift(() => File.Delete(path))),
            BlobSource.Stored { Key: var key } => store.Head(key)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                .Bind(held => store.Digests(key, held.Digests).Bind(digests => sent(
                    new UploadBody.Stored(held.Meta),
                    digests,
                    new BlobHeaders(
                        headers.ContentType | held.Meta.Headers.ContentType,
                        headers.ContentEncoding | held.Meta.Headers.ContentEncoding,
                        held.Meta.Headers.Metadata.AddOrUpdateRange(headers.Metadata.Pairs.Map(static entry => (entry.Key.ToLowerInvariant(), entry.Value))))))),
        };

    private static IO<(long Length, DateTime Written)> Stamped(FilePath path)
        => S3Interpreter.Answered(IO.lift(() => (new FileInfo(path).Length, Written: File.GetLastWriteTimeUtc(path))), path);

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest, Option<(string UploadId, Seq<PartDetail> Held)> resumed)
        => Send(resumed).Map(revision => Outcome(digest, revision, deduplicated: false));

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => Deduplicated(digest).Bind(IO<WriteOutcome<FileReceipt>> (present) => present.Match(
            Some: static held => IO.pure(held),
            None: () => (Body.Length <= Limit ? IO.pure(Seq<MultipartUpload>()) : Pending(Store, Key))
                .Bind(uploads => toSeq(uploads
                        .Filter(upload => string.Equals(upload.Key, Key, StringComparison.Ordinal) && Optional(upload.ChecksumAlgorithm) == Store.Algorithm)
                        .OrderByDescending(static upload => upload.Initiated))
                    .Head
                    .Traverse(Resumable)
                    .As())
                .Bind(found => Created(digest, found.Flatten()))
                | @catch(
                    static error => S3Interpreter.Reasoned(error, DataReason.Taken, DataReason.NotFound),
                    _ => Deduplicated(digest).Bind(raced => IO.lift(raced.ToFin(Fault.Of(DataReason.PreconditionFailed, Key)))))));

    private IO<Option<(string UploadId, Seq<PartDetail> Held)>> Resumable(MultipartUpload upload)
        => from listed in S3Interpreter.Found(Store.Pages(
               pages => pages.ListParts(new ListPartsRequest { BucketName = Store.Bucket, Key = Key, UploadId = upload.UploadId }).Parts,
               upload.UploadId))
           let expected = toHashSet(Parts.Map(static part => (part.Number, part.Length)))
           select listed.Map(parts => (
               upload.UploadId,
               Held: parts.Filter(part => part is { PartNumber: { } number, Size: { } size } && expected.Contains((number, size)))));

    private IO<Option<WriteOutcome<FileReceipt>>> Deduplicated(ContentDigest digest)
        => Store.Head(Key).Bind(found => IO.lift(found
            .Traverse(held => Fault
                .Unless(held.Digests.Find(digest.Kind).ForAll(entry => entry == digest), DataReason.Corrupt, Key)
                .Map(_ => Outcome(digest, held.Meta.Revision, deduplicated: true)))
            .As()));

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision, bool deduplicated)
        => new(new FileReceipt(Key, Body.Length, digest, Revision: revision), deduplicated);
}
