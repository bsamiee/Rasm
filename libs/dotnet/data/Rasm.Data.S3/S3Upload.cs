using System.Net;
using System.Net.Mime;
using System.Security.Cryptography;
using Amazon.Runtime;
using Amazon.Runtime.Internal.Util;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Util;
using CommunityToolkit.HighPerformance;
using Microsoft.Win32.SafeHandles;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, Func<long, IO<Stream>> Open) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static UploadBody Of(ReadOnlyMemory<byte> data) => new Local(data.Length, offset => useAsync(() => data[(int)offset..].AsStream()));

    internal static Local Of(SafeFileHandle file, long length) => new(length, offset => useAsync(Stream () => new FileWindow(file, offset, length - offset)));
}

internal sealed record S3Upload(Bucket Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests, Option<Precondition> When) {

    // --- [PARTS]

    internal const long MinimumPartSize = 5L << 20;
    internal const long MaximumPartSize = 5L << 30;
    private const int MaximumParts = 10_000;
    private static readonly FileStreamOptions s_encode = new() { Mode = FileMode.Open, Access = FileAccess.Write, Options = FileOptions.Asynchronous };

    private bool Single
        => Body.Length <= Body switch {
            UploadBody.Local => Store.PartSize,
            UploadBody.Stored => MaximumPartSize,
        };

    private Seq<(int Number, long Offset, long Length)> Parts {
        get {
            long size = long.Max(Store.PartSize, (Body.Length - 1) / MaximumParts + 1);
            return toSeq(Enumerable.Sequence(0L, Body.Length - 1, size))
                .Map((offset, index) => (Number: index + 1, Offset: offset, Length: long.Min(size, Body.Length - offset)))
                .Strict();
        }
    }

    // --- [REQUESTS]

    private string ContentType => Headers.ContentType.IfNone(() => AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(Key)));

    private TRequest Stamped<TRequest>(TRequest request, Func<TRequest, MetadataCollection> metadata) {
        MetadataCollection fields = metadata(request);
        Headers.Metadata.Iter(fields.Add);
        Digests.Values.Iter(digest => fields.Add(ObjectMetadata.Name(digest.Kind), digest.ToValue()));
        return request;
    }

    internal IO<Revision> Whole()
        => (Body switch {
            UploadBody.Local { Open: var open } => (
                from content in open(0)
                from response in Store.Send(Key, (s3, token) => s3.PutObjectAsync(Stamped(new PutObjectRequest {
                    BucketName = Store.Name,
                    Key = Key,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Algorithm,
                    IfMatch = When.IfMatch,
                    IfNoneMatch = When.IfNoneMatch,
                    ContentType = ContentType,
                    Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
                }, static request => request.Metadata), token), When.Refusal)
                select response.ETag).Bracket(),
            UploadBody.Stored { Source: var source } => Store
                .Send(Key, (s3, token) => s3.CopyObjectAsync(Stamped(new CopyObjectRequest {
                    SourceBucket = Store.Name,
                    SourceKey = source.Blob.Key,
                    DestinationBucket = Store.Name,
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
                | @catch(When.Refusal.IsCauseOf, error => CopyFailure(source.Blob, error)),
        })
            .Bind(etag => IO.lift(ObjectMetadata.Tag(Key, etag)));

    private IO<string> CopyFailure(BlobMeta source, Error error)
        => Store.Tested(source.Key, None).Bind(again => IO.fail<string>(again == Some(source.Revision)
            ? error
            : Fault.Of(DataReason.Corrupt, source.Key, inner: error)));

    private IO<(string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held)> Started()
        => Store
            .Send(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Name,
                Key = Key,
                ChecksumAlgorithm = Store.Algorithm,
                ChecksumType = Store.Algorithm is null ? null : ChecksumType.FULL_OBJECT,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Map(static response => (response.UploadId, Optional(response.ChecksumType), Held: HashMap<int, PartDetail>()));

    private IO<PartETag> Part(string uploadId, (int Number, long Offset, long Length) part)
        => Body switch {
            UploadBody.Local { Open: var open } => (
                from content in open(part.Offset)
                from response in Store.Send(Key, (s3, token) => s3.UploadPartAsync(new UploadPartRequest {
                    BucketName = Store.Name,
                    Key = Key,
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    PartSize = part.Length,
                    IsLastPart = part.Offset + part.Length == Body.Length,
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Algorithm,
                }, token))
                select new PartETag(response, copyChecksums: true)).Bracket(),
            UploadBody.Stored { Source: var source } => Store
                .Send(source.Blob.Key, (s3, token) => s3.CopyPartAsync(new CopyPartRequest {
                    SourceBucket = Store.Name,
                    SourceKey = source.Blob.Key,
                    DestinationBucket = Store.Name,
                    DestinationKey = Key,
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    FirstByte = part.Offset,
                    LastByte = part.Offset + part.Length - 1,
                    ETagToMatch = [source.Blob.Revision.To()],
                }, token), DataReason.Corrupt)
                .Map(static response => new PartETag(response, copyChecksums: true)),
        };

    private IO<Revision> Parted(Seq<(int Number, long Offset, long Length)> parts, (string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held) upload)
        => from sent in Store.Bounded(parts.Filter(part => !upload.Held.ContainsKey(part.Number)), part => Part(upload.UploadId, part))
           from completed in Store.Send(Key, (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
               BucketName = Store.Name,
               Key = Key,
               UploadId = upload.UploadId,
               PartETags = [.. upload.Held.Values, .. sent],
               ChecksumType = upload.ChecksumType.ValueUnsafe(),
               MpuObjectSize = Body.Length,
               IfMatch = When.IfMatch,
               IfNoneMatch = When.IfNoneMatch,
           }, token), When.Refusal)
           from revision in IO.lift(ObjectMetadata.Tag(Key, completed.ETag))
           select revision;

    // --- [CONDITIONS]

    internal IO<Revision> Sent()
        => from allowed in IO.lift(When.Fold<Fin<Unit>>(unit, (_, stated) => stated is Precondition.Absent ? Store.Conditions.Create : Store.Conditions.Replace))
           from tested in !Single || (Body is UploadBody.Stored && When.Exists(static stated => stated is Precondition.Matching))
               ? When.Traverse(_ => Store.Tested(Key, When)).As().Map(static _ => unit)
               : IO.pure(unit)
           from revision in Single
               ? Whole() | @catch(PreconditionFailed, Conflict)
               : Multipart()
           select revision;

    private IO<Revision> Conflict(Error error) => Store.Tested(Key, None).Bind(found => IO.fail<Revision>(found.IsSome ? error : Fault.Of(DataReason.NotFound, Key, inner: error)));

    private bool PreconditionFailed(Error error)
        => Body is UploadBody.Local && When.Exists(static stated => stated is Precondition.Matching) && DataReason.Conflict.IsCauseOf(error)
            && error.Inner.Bind(static inner => inner.Exception)
                .Exists(static thrown => thrown is AmazonServiceException { StatusCode: HttpStatusCode.PreconditionFailed });

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => from allowed in IO.lift(Store.Conditions.Create)
           from present in Present(digest)
           from result in present.Match(Some: static outcome => IO.pure(outcome), None: () => Created(digest))
           select result;

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest) {
        return (Single ? Whole() : Multipart(Optional(Body as UploadBody.Local)))
            .Map(revision => Outcome(digest, revision))
            | @catch(error => DataReason.Taken.IsCauseOf(error) || (!Single && DataReason.NotFound.IsCauseOf(error)), Winner);

        IO<WriteOutcome<FileReceipt>> Winner(Error error) => Present(digest).Bind(raced => IO.lift(raced.ToFin(Fault.Of(DataReason.PreconditionFailed, Key, inner: error))));
    }

    private IO<Option<WriteOutcome<FileReceipt>>> Present(ContentDigest digest) {
        return Store.Head(Key).Bind(found => found.Traverse(Verified).As());

        IO<WriteOutcome<FileReceipt>> Verified(ObjectMetadata held)
            => (from same in IO.lift(Fault.Unless(held.Blob.ByteCount == Body.Length, DataReason.Corrupt, Key))
                from verified in Store.Digested(held, digest.Kind)
                let receipt = new FileReceipt(Key, Body.Length, digest, Revision: verified.Blob.Revision)
                from matches in IO.lift(Fault.Unless(verified.Holds(receipt), DataReason.Corrupt, Key))
                select receipt).Map<WriteOutcome<FileReceipt>>(static receipt => new WriteOutcome<FileReceipt>.Deduplicated(receipt));
    }

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision) => new WriteOutcome<FileReceipt>.Created(new FileReceipt(Key, Body.Length, digest, Revision: revision));

    // --- [MULTIPART]

    private IO<Revision> Multipart(Option<UploadBody.Local> resume = default)
        => Body.Length > MaximumPartSize * MaximumParts
            ? IO.fail<Revision>(Fault.Of(DataReason.Invalid, (Key, Body.Length)))
            : from token in IO.token
              let parts = Parts
              from revision in resume.Match(Some: local => Candidate(local, parts), None: Started).Using(
                  upload => Parted(parts, upload),
                  (upload, result) => result.Match(
                      Succ: static _ => IO.pure(unit),
                      Fail: error => when(upload.Held.IsEmpty, resume.IsNone || token.IsCancellationRequested
                          ? Store.Abort(Key, upload.UploadId).Uninterrupted.IfFail(unit)
                          : when(DataReason.Taken.IsCauseOf(error), Store.Abort(Key, upload.UploadId)).As()).As()))
              select revision;

    private IO<(string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held)> Candidate(
        UploadBody.Local local, Seq<(int Number, long Offset, long Length)> parts) {
        return from pending in Store.Uploads(Key)
               let latest = Optional(pending
                   .Filter(upload => string.Equals(upload.Key, Key, StringComparison.Ordinal) && upload.ChecksumAlgorithm == Store.Algorithm
                       && (Store.Algorithm is null || upload.ChecksumType is null || upload.ChecksumType == ChecksumType.FULL_OBJECT))
                   .MaxBy(static upload => upload.Initiated))
               from selected in latest.Match(
                   Some: upload =>
                       from listed in Bucket.Found(Store.Pages(upload.UploadId, pages => pages.ListParts(new ListPartsRequest {
                           BucketName = Store.Name, Key = Key, UploadId = upload.UploadId,
                       }).Parts))
                       from verified in Store.Bounded(listed.IfNone(Seq<PartDetail>()), Verify)
                       from candidate in !verified.IsEmpty && verified.ForAll(static item => item.IsSome)
                           ? IO.pure((upload.UploadId, ChecksumType: Optional(upload.ChecksumType), Held: toHashMap(verified.Somes())))
                           : Started()
                       select candidate,
                   None: Started)
               select selected;

        IO<Option<(int Number, PartDetail Detail)>> Verify(PartDetail part)
            => part is { PartNumber: int number, Size: { } size, ETag: { } etag }
                && number > 0 && number <= parts.Count && parts[number - 1] is var spec && spec.Length == size
                ? (from content in local.Open(spec.Offset)
                   from slice in use(() => new PartialWrapperStream(content, size))
                   from md5 in IO.liftVAsync(env => MD5.HashDataAsync(slice, env.Token))
                   select Some((Number: number, Detail: part))
                       .Filter(_ => string.Equals(Convert.ToHexStringLower(md5), etag.Trim('"'), StringComparison.OrdinalIgnoreCase))).Bracket()
                : IO.pure(Option<(int Number, PartDetail Detail)>.None);
    }

    // --- [WRITES]

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(Bucket store, BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => (target switch {
            BlobTarget.Named { Key: var key } => (S3Interpreter.Key(key), when.Stated)
                .Apply(static (valid, condition) => (Key: valid, When: condition, Digest: DigestKind.Xxh128))
                .As(),
            BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => S3Interpreter.Key(prefix)
                .Bind(static valid => S3Interpreter.Key(valid.TrimEnd('/')))
                .Map(root => (Key: root, When: WriteConditions.Absent, Digest: kind)),
        },
                source switch {
                    BlobSource.Stored { Key: var key } => S3Interpreter.Key(key).Map(static _ => unit),
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File => unit,
                },
                ObjectMetadata.Validated(headers))
            .Apply((destination, _, effective) => Sourced(store, source, destination.Digest, effective, (body, merged, digests) => {
                ContentDigest digest = digests[destination.Digest];
                return target switch {
                    BlobTarget.Named => new S3Upload(store, destination.Key, body, merged, digests, destination.When).Named(digest),
                    BlobTarget.ContentAddressed => IO.lift(S3Interpreter.Key($"{destination.Key}/{digest.Hex}"))
                        .Bind(key => new S3Upload(store, key, body, merged, digests, destination.When).Shared(digest)),
                };
            }))
            .As();

    private IO<WriteOutcome<FileReceipt>> Named(ContentDigest digest) => Sent().Map(revision => Outcome(digest, revision));

    private static IO<WriteOutcome<FileReceipt>> Sourced(Bucket store, BlobSource source, DigestKind digest, BlobHeaders headers,
        Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> sent)
        => source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => HashMap((digest, ContentDigest.Compute(digest, data.Span))))
                .Bind(digests => sent(UploadBody.Of(data), headers, digests)),
            BlobSource.File { Path: var path } => (
                from before in Stat(path)
                from file in Opened(path)
                from opened in Stamp(file)
                from same in guard<Error>(before.Stamp == opened, () => Fault.Of(DataReason.Corrupt, path))
                let body = UploadBody.Of(file, opened.Length)
                from hashed in body.Open(0).Bind(content => Bucket.Answered(path, Bucket.Digest(content, digest, opened.Length))).Bracket()
                from outcome in sent(
                    body,
                    headers with {
                        ContentType = headers.ContentType
                            || Some(AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(path.To()))).Filter(static type => type is not MediaTypeNames.Application.Octet),
                    },
                    HashMap((digest, hashed)))
                from after in Bucket.Found(Stat(path))
                from current in Stamp(file)
                from settled in (after == Some(before) && current == opened, outcome) switch {
                    (true, _) => IO.pure(unit),
                    (false, WriteOutcome<FileReceipt>.Deduplicated) => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path)),
                    (false, WriteOutcome<FileReceipt>.Created { Value: var receipt }) => store
                        .Delete(receipt.Key, receipt.Revision.Map(Precondition (held) => new Precondition.Matching(held)))
                        .Uninterrupted
                        .MapFail(refused => Fault.Of(DataReason.Corrupt, path) + refused)
                        .Bind(_ => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path))),
                }
                select outcome).Bracket(),
            BlobSource.Writer { Encode: var encode } => (
                from path in use(
                    Bucket.Answered(typeof(BlobSource.Writer), IO.lift(Path.GetTempFileName)),
                    static path => Bucket.Answered(path, IO.lift(() => File.Delete(path))).Uninterrupted)
                from file in IO.lift(FilePath.From(path))
                from written in Bucket.Answered(file, IO.lift(() => new DigestStream(new FileStream(file, s_encode), digest))
                    .Using(hashing => encode(hashing).Map(_ => (hashing.Digest, ByteCount: hashing.Position))))
                from input in Opened(file)
                from outcome in sent(UploadBody.Of(input, written.ByteCount), headers, HashMap((digest, written.Digest)))
                select outcome).Bracket(),
            BlobSource.Stored { Key: var key } => store.Head(key)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                .Bind(held => store.Digested(held, digest))
                .Bind(held => sent(new UploadBody.Stored(held), headers.Over(held.Blob.Headers), held.Digests)),
        };

    private static IO<SafeFileHandle> Opened(FilePath path)
        => use(Bucket.Answered(path, IO.lift(() => File.OpenHandle(path, options: FileOptions.Asynchronous | FileOptions.RandomAccess))));

    private static IO<(long Length, DateTime Written)> Stamp(SafeFileHandle file)
        => IO.lift(() => (RandomAccess.GetLength(file), File.GetLastWriteTimeUtc(file)));

    private static IO<((long Length, DateTime Written) Stamp, Option<(ulong VolumeId, ulong FileId)> Identity)> Stat(FilePath path)
        => Bucket.Answered(path,
            from stamp in IO.lift(() => (new FileInfo(path).Length, File.GetLastWriteTimeUtc(path)))
            from identity in FilePublication.Identity(path, follow: true)
            select (stamp, identity));
}

file sealed class FileWindow(SafeFileHandle file, long offset, long length) : Stream {
    public override bool CanRead => true;

    public override bool CanSeek => true;

    public override bool CanWrite => false;

    public override long Length => length;

    public override long Position {
        get;
        set => field = value >= 0 ? value : throw new ArgumentOutOfRangeException(nameof(value));
    }

    public override int Read(Span<byte> buffer)
        => Available(buffer.Length) is > 0 and var count ? Advanced(RandomAccess.Read(file, buffer[..count], offset + Position)) : 0;

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        cancellationToken.ThrowIfCancellationRequested();
        return Available(buffer.Length) is > 0 and var count
            ? Advanced(await RandomAccess.ReadAsync(file, buffer[..count], offset + Position, cancellationToken).ConfigureAwait(false))
            : 0;
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override long Seek(long offset, SeekOrigin origin) => Position = origin switch {
        SeekOrigin.Begin => offset,
        SeekOrigin.Current => Position + offset,
        SeekOrigin.End => Length + offset,
    };

    public override void Flush() => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    private int Available(int requested) => (int)long.Clamp(length - Position, 0, requested);

    private int Advanced(int count) {
        Position += count;
        return count;
    }
}
