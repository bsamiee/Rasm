using System.Buffers;
using System.Net.Mime;
using System.Security.Cryptography;
using Amazon.Runtime;
using Amazon.Runtime.Internal.Util;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Util;
using Amazon.Util;
using Rasm.S3.Objects;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3.Transfers;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record S3Upload(Bucket Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests, Option<Precondition> When) {

    // --- [PARTS]

    internal const long MinimumPartSize = 5L << 20;
    internal const long MaximumPartSize = 5L << 30;
    private const int MaximumParts = 10_000;
    private static readonly SearchValues<char> s_hex = SearchValues.Create("0123456789abcdefABCDEF");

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
                    Key = Store.StorageKey(Key),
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
                .Send(Key, (s3, token) => s3.CopyObjectAsync(BuildCopyRequest(source), token), When.Refusal)
                .Map(static response => response.ETag)
                | @catch(When.Refusal.IsCauseOf, error => CopyFailure(source.Blob, error)),
        })
            .Bind(etag => IO.lift(ObjectMetadata.Tag(Key, etag)));

    private CopyObjectRequest BuildCopyRequest(ObjectMetadata source) {
        CopyObjectRequest request = Stamped(new CopyObjectRequest {
            SourceBucket = Store.Name,
            SourceKey = Store.StorageKey(source.Blob.Key),
            DestinationBucket = Store.Name,
            DestinationKey = Store.StorageKey(Key),
            ETagToMatch = source.Blob.Revision.To(),
            MetadataDirective = S3MetadataDirective.REPLACE,
            ContentType = ContentType,
            ContentEncoding = Headers.ContentEncoding.ValueUnsafe(),
            IfMatch = When.IfMatch,
            IfNoneMatch = When.IfNoneMatch,
        }, static copy => copy.Metadata);
        (Store.Profile switch {
            S3Profile.CloudflareR2 => When.Bind(static precondition => precondition switch {
                Precondition.Matching { Revision: var revision } => Some((Name: "cf-copy-destination-if-match", Value: revision.To())),
                Precondition.Absent => Some((Name: "cf-copy-destination-if-none-match", Value: "*")),
                Precondition.Exists or Precondition.AtVersion => None,
            }),
            S3Profile.Standard => Option<(string Name, string Value)>.None,
        }).Iter(field => request.Headers[field.Name] = field.Value);
        return request;
    }

    private IO<string> CopyFailure(BlobMeta source, Error error)
        => Store.Tested(source.Key, None).Bind(again => IO.fail<string>(again == Some(source.Revision)
            ? error
            : Fault.Of(StorageReason.Corrupt, source.Key, inner: error)));

    private IO<MultipartSession> Started(Option<UploadAttemptKey> attemptKey)
        => Store
            .Send(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Name,
                Key = Store.StorageKey(Key),
                ChecksumAlgorithm = Store.Algorithm,
                ChecksumType = Store.Algorithm is null ? null : ChecksumType.FULL_OBJECT,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Map(static response => new MultipartSession(response.UploadId, Optional(response.ChecksumType), Owned: true))
            .Bind(session => IO.lift(() => attemptKey.Iter(key => Store.TrackOwnedUpload(key, session))).Map(_ => session));

    private IO<PartETag> Part(string uploadId, (int Number, long Offset, long Length) part)
        => Body switch {
            UploadBody.Local { Open: var open } => (
                from content in open(part.Offset)
                from response in Store.Send(Key, (s3, token) => s3.UploadPartAsync(new UploadPartRequest {
                    BucketName = Store.Name,
                    Key = Store.StorageKey(Key),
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
                    SourceKey = Store.StorageKey(source.Blob.Key),
                    DestinationBucket = Store.Name,
                    DestinationKey = Store.StorageKey(Key),
                    UploadId = uploadId,
                    PartNumber = part.Number,
                    FirstByte = part.Offset,
                    LastByte = part.Offset + part.Length - 1,
                    ETagToMatch = [source.Blob.Revision.To()],
                }, token), StorageReason.Corrupt)
                .Map(static response => new PartETag(response, copyChecksums: true)),
        };

    private IO<Revision> Parted(Seq<(int Number, long Offset, long Length)> parts,
        MultipartSession upload)
        => from sent in Store.Bounded(parts.Filter(part => !upload.Held.ContainsKey(part.Number)), part => Part(upload.UploadId, part))
           from completed in Store.Send(Key, (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
               BucketName = Store.Name,
               Key = Store.StorageKey(Key),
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

    private IO<Revision> Conflict(Error error) => Store.Tested(Key, None).Bind(found => IO.fail<Revision>(found.IsSome ? error : Fault.Of(StorageReason.NotFound, Key, inner: error)));

    private bool PreconditionFailed(Error error)
        => Body is UploadBody.Local && When.Exists(static stated => stated is Precondition.Matching) && StorageReason.Conflict.IsCauseOf(error) && Bucket.IsHttp412(error);

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => from allowed in IO.lift(Store.Conditions.Create)
           from present in Present(digest)
           from result in present.Match(Some: static outcome => IO.pure(outcome), None: () => Created(digest))
           select result;

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest) {
        return (Single ? Whole() : Multipart(Optional(Body as UploadBody.Local).Map(local => (local, digest))))
            .Map(revision => Outcome(digest, revision))
            | @catch(error => StorageReason.Taken.IsCauseOf(error) || (!Single && StorageReason.NotFound.IsCauseOf(error)), Winner);

        IO<WriteOutcome<FileReceipt>> Winner(Error error) => Present(digest).Bind(raced => IO.lift(raced.ToFin(Fault.Of(StorageReason.PreconditionFailed, Key, inner: error))));
    }

    private IO<Option<WriteOutcome<FileReceipt>>> Present(ContentDigest digest) {
        return Store.Head(Key).Bind(found => found.Traverse(Verified).As());

        IO<WriteOutcome<FileReceipt>> Verified(ObjectMetadata held)
            => (from same in IO.lift(Fault.Unless(held.Blob.ByteCount == Body.Length, StorageReason.Corrupt, Key))
                from verified in Store.Digested(held, digest.Kind)
                let receipt = new FileReceipt(Key, Body.Length, digest, Revision: verified.Blob.Revision)
                from matches in IO.lift(Fault.Unless(verified.Holds(receipt), StorageReason.Corrupt, Key))
                select receipt).Map<WriteOutcome<FileReceipt>>(static receipt => new WriteOutcome<FileReceipt>.Deduplicated(receipt));
    }

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision) => new WriteOutcome<FileReceipt>.Created(new FileReceipt(Key, Body.Length, digest, Revision: revision));

    // --- [MULTIPART]

    private IO<Revision> Multipart(Option<(UploadBody.Local Local, ContentDigest Digest)> resume = default)
        => IO.lift(Fault.Unless(Body.Length <= MaximumPartSize * MaximumParts, StorageReason.Invalid, (Key, Body.Length)))
            .Bind(_ => from token in IO.token
                       let parts = Parts
                       let attempt = resume.Map(r => new UploadAttemptKey(Store.StorageKey(Key), r.Digest, Body.Length, Headers with {
                           ContentType = Some(ContentType),
                           Metadata = toMap(toSeq(Headers.Metadata.Pairs).Map(static pair => (pair.Key.ToUpperInvariant(), pair.Value))),
                       }))
                       from revision in resume.Map(r => Candidate(r.Local, attempt, parts)).IfNone(() => Started(None))
                           .Using(upload => Parted(parts, upload), (upload, result) => Release(upload, attempt, result, token))
                       select revision);

    private IO<Unit> Forget(Option<UploadAttemptKey> attempt, MultipartSession session)
        => IO.lift(() => attempt.Iter(key => Store.ForgetOwnedUpload(key, session)));

    private IO<Unit> Abort(Option<UploadAttemptKey> attempt, MultipartSession session)
        => Forget(attempt, session) >> Store.Abort(Key, session.UploadId).Uninterrupted.IfFail(unit);

    private IO<Unit> Release(MultipartSession upload, Option<UploadAttemptKey> attempt, Fin<Revision> result, CancellationToken token)
        => when(upload.Owned, result.Match(
            Succ: _ => Forget(attempt, upload),
            Fail: error => when(attempt.IsNone || token.IsCancellationRequested || Final(error), Abort(attempt, upload)))).As();

    private static bool Final(Error error)
        => StorageReason.IsCancelled(error)
            || Seq(StorageReason.Taken, StorageReason.NotFound, StorageReason.Invalid, StorageReason.AccessDenied,
                StorageReason.Unsupported, StorageReason.Corrupt, StorageReason.Unreadable).Exists(reason => reason.IsCauseOf(error));

    private IO<MultipartSession> Candidate(UploadBody.Local local, Option<UploadAttemptKey> attempt, Seq<(int Number, long Offset, long Length)> parts) {
        string storageKey = Store.StorageKey(Key);
        return attempt.Bind(Store.FindOwnedUpload).Match(
            Some: held => Inspect(held, acceptEmpty: true).Bind(candidate => candidate switch {
                (false, _) => Forget(attempt, held).Bind(_ => Foreign()),
                (true, { IsSome: true } verified) => IO.lift(verified.ToFin(Fault.Of(StorageReason.Corrupt, Key))),
                (true, _) => Abort(attempt, held).Bind(_ => Started(attempt)),
            }),
            None: Foreign);

        IO<MultipartSession> Foreign()
            => Headers.ContentType.IsSome || Headers.ContentEncoding.IsSome || !Headers.Metadata.IsEmpty
                ? Started(attempt)
                : Store.Uploads(Key).Bind(pending => Optional(pending
                    .Filter(upload => string.Equals(upload.Key, storageKey, StringComparison.Ordinal) && upload.ChecksumAlgorithm == Store.Algorithm
                        && (Store.Algorithm is null || upload.ChecksumType is null || upload.ChecksumType == ChecksumType.FULL_OBJECT))
                    .MaxBy(static upload => upload.Initiated))
                    .Match(Some: upload => Inspect(new MultipartSession(upload.UploadId, Optional(upload.ChecksumType), Owned: false), acceptEmpty: false)
                            .Bind(checkedUpload => checkedUpload.Valid.Map(IO.pure).IfNone(() => Started(attempt))),
                        None: () => Started(attempt)));

        IO<(bool Found, Option<MultipartSession> Valid)> Inspect(MultipartSession session, bool acceptEmpty)
            => Bucket.Found(Store.Pages(session.UploadId, pages => pages.ListParts(new ListPartsRequest {
                BucketName = Store.Name, Key = storageKey, UploadId = session.UploadId,
            }).Parts))
                .Bind(listed => listed.Match(
                    Some: held => Store.Bounded(held, part => VerifyPart(local, parts, part)).Map(verified =>
                        (true, Some(session with { Held = toHashMap(verified.Somes()) })
                            .Filter(_ => (acceptEmpty || !verified.IsEmpty) && verified.ForAll(static item => item.IsSome)))),
                    None: static () => IO.pure((false, Option<MultipartSession>.None))));
    }

    private IO<Option<(int Number, PartDetail Detail)>> VerifyPart(UploadBody.Local local, Seq<(int Number, long Offset, long Length)> parts, PartDetail part) {
        return (part.PartNumber, part.Size) switch {
            (int number, long size) when number > 0 && number <= parts.Count && parts[number - 1].Length == size => Verify(parts[number - 1]),
            _ => IO.pure(Option<(int Number, PartDetail Detail)>.None),
        };

        IO<Option<(int Number, PartDetail Detail)>> Verify((int Number, long Offset, long Length) spec) {
            Option<(CoreChecksumAlgorithm Algorithm, string Expected)> selected = Seq<(ChecksumAlgorithm Service, CoreChecksumAlgorithm Algorithm, string? Value)>(
                    (ChecksumAlgorithm.CRC64NVME, CoreChecksumAlgorithm.CRC64NVME, part.ChecksumCRC64NVME),
                    (ChecksumAlgorithm.SHA256, CoreChecksumAlgorithm.SHA256, part.ChecksumSHA256),
                    (ChecksumAlgorithm.CRC32C, CoreChecksumAlgorithm.CRC32C, part.ChecksumCRC32C),
                    (ChecksumAlgorithm.CRC32, CoreChecksumAlgorithm.CRC32, part.ChecksumCRC32),
                    (ChecksumAlgorithm.SHA1, CoreChecksumAlgorithm.SHA1, part.ChecksumSHA1),
                    (ChecksumAlgorithm.SHA512, CoreChecksumAlgorithm.SHA512, part.ChecksumSHA512))
                .Choose(row => Optional(row.Value).Filter(text => text.Length > 0 && (Store.Algorithm is null || row.Service == Store.Algorithm))
                    .Map(text => (row.Algorithm, Expected: text)))
                .Head;
            return selected.Match(
                Some: checksum => Verified(
                    slice => use(() => CryptoUtilFactory.GetChecksumInstance(checksum.Algorithm))
                        .Bind(hasher => IO.liftAsync(env => hasher.ComputeHashAsync(slice, env.Token))).Bracket(),
                    bytes => string.Equals(Convert.ToBase64String(bytes), checksum.Expected, StringComparison.Ordinal), spec),
                None: () => (Store.Algorithm, part.ChecksumMD5, part.ETag?.Trim('"')) switch {
                    (null, { Length: > 0 } expected, _) => Verified(Md5, bytes => string.Equals(Convert.ToBase64String(bytes), expected, StringComparison.Ordinal), spec),
                    (null, _, { Length: 32 } etag) when !etag.AsSpan().ContainsAnyExcept(s_hex)
                        => Verified(Md5, bytes => string.Equals(Convert.ToHexStringLower(bytes), etag, StringComparison.OrdinalIgnoreCase), spec),
                    _ => IO.pure(Option<(int Number, PartDetail Detail)>.None),
                });
        }

        IO<Option<(int Number, PartDetail Detail)>> Verified(Func<Stream, IO<byte[]>> compute, Func<byte[], bool> matches,
            (int Number, long Offset, long Length) spec)
            => (from content in local.Open(spec.Offset)
                from slice in use(() => new PartialWrapperStream(content, spec.Length))
                from bytes in compute(slice)
                select Some((spec.Number, Detail: part)).Filter(_ => matches(bytes))).Bracket();

        static IO<byte[]> Md5(Stream slice) => IO.liftVAsync(env => MD5.HashDataAsync(slice, env.Token));
    }

    // --- [WRITES]

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(Bucket store, BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => (target switch {
            BlobTarget.Named { Key: var key } => (store.ValidKey(key), when.Stated)
                .Apply(static (valid, condition) => (Key: valid, When: condition, Digest: DigestKind.Xxh128))
                .As(),
            BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => store.ValidKey(prefix)
                .Bind(valid => store.ValidKey(valid.TrimEnd('/')))
                .Map(root => (Key: root, When: WriteConditions.Absent, Digest: kind)),
        },
                source switch {
                    BlobSource.Stored { Key: var key } => store.ValidKey(key).Map(static _ => unit),
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File => unit,
                },
                ObjectMetadata.Validated(headers))
            .Apply((destination, _, effective) => Sourced(store, source, destination.Digest, effective, (body, merged, digests) => {
                ContentDigest digest = digests[destination.Digest];
                return target switch {
                    BlobTarget.Named => new S3Upload(store, destination.Key, body, merged, digests, destination.When).Named(digest),
                    BlobTarget.ContentAddressed => IO.lift(store.ValidKey($"{destination.Key}/{digest.Hex}"))
                        .Bind(key => new S3Upload(store, key, body, merged, digests, destination.When).Shared(digest)),
                };
            }))
            .As();

    private IO<WriteOutcome<FileReceipt>> Named(ContentDigest digest) => Sent().Map(revision => Outcome(digest, revision));

    private static IO<WriteOutcome<FileReceipt>> Sourced(Bucket store, BlobSource source, DigestKind digest, BlobHeaders headers,
        Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> sent) {
        return source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => ContentDigest.Compute(digest, data.Span))
                .Bind(computed => sent(UploadBody.Of(data), headers, HashMap((digest, computed)))),
            BlobSource.File { Path: var path } => Encoded(path, output => IO.lift(() => new FileStream(path, new FileStreamOptions {
                Mode = FileMode.Open, Access = FileAccess.Read, Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
            })).Using(input => (
                from before in Stamp(input, path)
                from _ in IO.liftAsync(env => input.CopyToAsync(output, env.Token).ToUnit())
                from after in Stamp(input, path)
                select before == after && output.Position == before.Length).Bind(stable => IO.lift(Fault.Unless(stable, StorageReason.Corrupt, path)))),
                headers with {
                    ContentType = headers.ContentType
                        || Some(AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(path.To()))).Filter(static type => type is not MediaTypeNames.Application.Octet),
                }),
            BlobSource.Writer { Encode: var encode } => Encoded(typeof(BlobSource.Writer), encode, headers),
            BlobSource.Stored { Key: var key } => store.Head(key)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, key))))
                .Bind(held => store.Digested(held, digest))
                .Bind(held => sent(new UploadBody.Stored(held), headers.Over(held.Blob.Headers), held.Digests)),
        };

        IO<WriteOutcome<FileReceipt>> Encoded(object subject, Func<Stream, IO<Unit>> encode, BlobHeaders effective)
            => store.Answered(subject, UploadBody.Encode(store.WriterSpillBytes, digest, encode, (body, written) => sent(body, effective, HashMap((digest, written)))));
    }

    private static IO<(long Length, DateTime Written, Option<(ulong VolumeId, ulong FileId)> Identity)> Stamp(FileStream file, FilePath path)
        => from handle in FilePublication.Identity(file.SafeFileHandle, path)
           from linked in FilePublication.Identity(path, follow: true)
           from matched in guard<Error>(handle.IsSome && handle == linked, () => Fault.Of(StorageReason.Corrupt, path))
           from stamp in IO.lift(() => (file.Length, File.GetLastWriteTimeUtc(file.SafeFileHandle), handle))
           select stamp;
}

internal sealed record MultipartSession(string UploadId, Option<ChecksumType> ChecksumType, bool Owned) {
    internal HashMap<int, PartDetail> Held { get; init; }
}

internal sealed record UploadAttemptKey(string StorageKey, ContentDigest Digest, long ByteCount, BlobHeaders Headers);
