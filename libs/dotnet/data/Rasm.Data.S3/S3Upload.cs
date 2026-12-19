using System.Buffers;
using System.Globalization;
using System.Net.Mime;
using System.Security.Cryptography;
using System.Text;
using Amazon.Runtime;
using Amazon.Runtime.Internal.Util;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Util;
using Amazon.Util;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Microsoft.Win32.SafeHandles;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, string SourceIdentity, Func<long, IO<Stream>> Open) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static Local Of(ReadOnlyMemory<byte> data, Option<string> sourceIdentity = default)
        => new(data.Length, sourceIdentity.IfNone(() => $"bytes:{data.Length}"), offset => useAsync(() => data[(int)offset..].AsStream()));

    internal static Local Of(SafeFileHandle file, long length, string sourceIdentity)
        => new(length, sourceIdentity, offset => useAsync(Stream () => new FileWindow(file, offset, length - offset)));
}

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

    private bool HasCustomHeaders => Headers.ContentType.IsSome || Headers.ContentEncoding.IsSome || !Headers.Metadata.IsEmpty;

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

    private string MetadataFingerprint() {
        using IncrementalHash hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        AppendField(hash, "ct", ContentType);
        Headers.ContentEncoding.Iter(encoding => AppendField(hash, "ce", encoding));
        Headers.Metadata.Pairs.OrderBy(static pair => pair.Key, StringComparer.OrdinalIgnoreCase)
            .Iter(pair => AppendField(hash, pair.Key.ToLowerInvariant(), pair.Value));
        Digests.Values.OrderBy(static digest => digest.Kind.Key, StringComparer.Ordinal)
            .Iter(digest => AppendField(hash, ObjectMetadata.Name(digest.Kind), digest.ToValue()));
        return Convert.ToHexStringLower(hash.GetHashAndReset());
    }

    private static void AppendField(IncrementalHash hash, string name, string value) {
        hash.AppendData(Encoding.UTF8.GetBytes(name));
        hash.AppendData("\0"u8);
        hash.AppendData(Encoding.UTF8.GetBytes(value));
        hash.AppendData("\n"u8);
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
        if (Store.Profile is S3Profile.CloudflareR2) {
            if (When.IfMatch is { } match)
                request.Headers["cf-copy-destination-if-match"] = match;
            if (When.IfNoneMatch is { } noneMatch)
                request.Headers["cf-copy-destination-if-none-match"] = noneMatch;
        }

        return request;
    }

    private IO<string> CopyFailure(BlobMeta source, Error error)
        => Store.Tested(source.Key, None).Bind(again => IO.fail<string>(again == Some(source.Revision)
            ? error
            : Fault.Of(DataReason.Corrupt, source.Key, inner: error)));

    private IO<(string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held, bool Owned)> Started(Option<UploadAttemptKey> attemptKey)
        => Store
            .Send(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Name,
                Key = Store.StorageKey(Key),
                ChecksumAlgorithm = Store.Algorithm,
                ChecksumType = Store.Algorithm is null ? null : ChecksumType.FULL_OBJECT,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Bind(response => {
                Option<ChecksumType> checksumType = Optional(response.ChecksumType);
                return IO.lift(() => {
                    attemptKey.Iter(key => Store.TrackOwnedUpload(key, new OwnedUpload(response.UploadId, checksumType)));
                    return (response.UploadId, ChecksumType: checksumType, Held: HashMap<int, PartDetail>(), Owned: true);
                });
            });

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
                }, token), DataReason.Corrupt)
                .Map(static response => new PartETag(response, copyChecksums: true)),
        };

    private IO<Revision> Parted(Seq<(int Number, long Offset, long Length)> parts,
        (string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held, bool Owned) upload)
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

    private IO<Revision> Conflict(Error error) => Store.Tested(Key, None).Bind(found => IO.fail<Revision>(found.IsSome ? error : Fault.Of(DataReason.NotFound, Key, inner: error)));

    private bool PreconditionFailed(Error error)
        => Body is UploadBody.Local && When.Exists(static stated => stated is Precondition.Matching) && DataReason.Conflict.IsCauseOf(error) && Bucket.IsHttp412(error);

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => from allowed in IO.lift(Store.Conditions.Create)
           from present in Present(digest)
           from result in present.Match(Some: static outcome => IO.pure(outcome), None: () => Created(digest))
           select result;

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest) {
        return (Single ? Whole() : Multipart(Optional(Body as UploadBody.Local).Map(local => (local, digest))))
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

    private IO<Revision> Multipart(Option<(UploadBody.Local Local, ContentDigest Digest)> resume = default) {
        if (Body.Length > MaximumPartSize * MaximumParts)
            return IO.fail<Revision>(Fault.Of(DataReason.Invalid, (Key, Body.Length)));

        Option<UploadAttemptKey> attemptKey = resume.Map(r => new UploadAttemptKey(
            Store.StorageKey(Key), r.Digest, MetadataFingerprint(), Optional(Store.Algorithm?.Value), Store.PartSize, r.Local.SourceIdentity));
        return from token in IO.token
               let parts = Parts
               from revision in resume.Match(
                       Some: r => Candidate(r.Local, attemptKey, parts),
                       None: () => Started(None))
                   .Using(
                       upload => Parted(parts, upload),
                       (upload, result) => ReleaseUpload(upload, attemptKey, resume.IsSome, result, token))
               select revision;
    }

    private IO<Unit> ReleaseUpload((string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held, bool Owned) upload,
        Option<UploadAttemptKey> attemptKey, bool resumable, Fin<Revision> result, CancellationToken token)
        => result.Match(
            Succ: _ => IO.lift(() => {
                if (upload.Owned)
                    attemptKey.Iter(key => Store.ForgetOwnedUpload(key, new OwnedUpload(upload.UploadId, upload.ChecksumType)));
                return unit;
            }),
            Fail: error => !upload.Owned
                ? IO.pure(unit)
                : !resumable || token.IsCancellationRequested || IsCancelled(error) || DataReason.Taken.IsCauseOf(error) || DataReason.NotFound.IsCauseOf(error)
                    || DataReason.Invalid.IsCauseOf(error) || DataReason.AccessDenied.IsCauseOf(error)
                    || DataReason.Unsupported.IsCauseOf(error) || DataReason.Corrupt.IsCauseOf(error) || DataReason.Unreadable.IsCauseOf(error)
                    ? IO.lift(() => attemptKey.Iter(key => Store.ForgetOwnedUpload(key, new OwnedUpload(upload.UploadId, upload.ChecksumType))))
                        .Bind(_ => Store.Abort(Key, upload.UploadId).Uninterrupted.IfFail(unit))
                    : IO.pure(unit));

    private static bool IsCancelled(Error error)
        => error switch {
            ManyErrors group => group.Errors.Exists(IsCancelled),
            Fault<DataReason> => false,
            _ => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(),
        };

    private IO<(string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held, bool Owned)> Candidate(
        UploadBody.Local local, Option<UploadAttemptKey> attemptKey, Seq<(int Number, long Offset, long Length)> parts)
        => attemptKey.Bind(Store.FindOwnedUpload).Match(
            Some: owned => Bucket.Found(Store.Pages(owned.UploadId, pages => pages.ListParts(new ListPartsRequest {
                    BucketName = Store.Name, Key = Store.StorageKey(Key), UploadId = owned.UploadId,
                }).Parts))
                .Bind(listed => listed.Match(
                    None: () => IO.lift(() => attemptKey.Iter(key => Store.ForgetOwnedUpload(key, owned)))
                        .Bind(_ => HasCustomHeaders ? Started(attemptKey) : ResumeExternal(local, attemptKey, parts)),
                    Some: heldParts => Store.Bounded(heldParts, part => VerifyPart(local, parts, part))
                        .Bind(verified => verified.ForAll(static item => item.IsSome)
                            ? IO.pure((owned.UploadId, owned.ChecksumType, Held: toHashMap(verified.Somes()), Owned: true))
                            : IO.lift(() => attemptKey.Iter(key => Store.ForgetOwnedUpload(key, owned)))
                                .Bind(_ => Store.Abort(Key, owned.UploadId).Uninterrupted.IfFail(unit))
                                .Bind(_ => Started(attemptKey))))),
            None: () => HasCustomHeaders ? Started(attemptKey) : ResumeExternal(local, attemptKey, parts));

    private IO<(string UploadId, Option<ChecksumType> ChecksumType, HashMap<int, PartDetail> Held, bool Owned)> ResumeExternal(
        UploadBody.Local local, Option<UploadAttemptKey> attemptKey, Seq<(int Number, long Offset, long Length)> parts) {
        string storageKey = Store.StorageKey(Key);
        return from pending in Store.Uploads(Key)
               let latest = Optional(pending
                   .Filter(upload => string.Equals(upload.Key, storageKey, StringComparison.Ordinal) && upload.ChecksumAlgorithm == Store.Algorithm
                       && (Store.Algorithm is null || upload.ChecksumType is null || upload.ChecksumType == ChecksumType.FULL_OBJECT))
                   .MaxBy(static upload => upload.Initiated))
               from selected in latest.Match(
                   Some: upload =>
                       from listed in Bucket.Found(Store.Pages(upload.UploadId, pages => pages.ListParts(new ListPartsRequest {
                           BucketName = Store.Name, Key = storageKey, UploadId = upload.UploadId,
                       }).Parts))
                       from verified in Store.Bounded(listed.IfNone(Seq<PartDetail>()), part => VerifyPart(local, parts, part))
                       from candidate in !verified.IsEmpty && verified.ForAll(static item => item.IsSome)
                           ? IO.pure((upload.UploadId, ChecksumType: Optional(upload.ChecksumType), Held: toHashMap(verified.Somes()), Owned: false))
                           : Started(attemptKey)
                       select candidate,
                   None: () => Started(attemptKey))
               select selected;
    }

    private IO<Option<(int Number, PartDetail Detail)>> VerifyPart(UploadBody.Local local, Seq<(int Number, long Offset, long Length)> parts, PartDetail part) {
        if (part is not { PartNumber: int number, Size: { } size } || number <= 0 || number > parts.Count)
            return IO.pure(Option<(int Number, PartDetail Detail)>.None);

        (int Number, long Offset, long Length) spec = parts[number - 1];
        if (spec.Length != size)
            return IO.pure(Option<(int Number, PartDetail Detail)>.None);

        Option<(CoreChecksumAlgorithm Algorithm, string Expected)> checksum = (Store.Algorithm?.Value) switch {
            "CRC64NVME" => Optional(part.ChecksumCRC64NVME).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC64NVME, value)),
            "CRC32C" => Optional(part.ChecksumCRC32C).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC32C, value)),
            "CRC32" => Optional(part.ChecksumCRC32).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC32, value)),
            "SHA256" => Optional(part.ChecksumSHA256).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA256, value)),
            "SHA1" => Optional(part.ChecksumSHA1).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA1, value)),
            "SHA512" => Optional(part.ChecksumSHA512).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA512, value)),
            null => Optional(part.ChecksumCRC64NVME).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC64NVME, value))
                | Optional(part.ChecksumSHA256).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA256, value))
                | Optional(part.ChecksumCRC32C).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC32C, value))
                | Optional(part.ChecksumCRC32).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.CRC32, value))
                | Optional(part.ChecksumSHA1).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA1, value))
                | Optional(part.ChecksumSHA512).Filter(static value => value.Length > 0).Map(static value => (CoreChecksumAlgorithm.SHA512, value)),
            _ => None,
        };

        return checksum.Match(
            Some: check => VerifyAlgorithmChecksum(local, spec, part, check.Algorithm, check.Expected),
            None: () => Store.Algorithm is not null
                ? IO.pure(Option<(int Number, PartDetail Detail)>.None)
                : VerifyMd5Part(local, spec, part));
    }

    private static IO<Option<(int Number, PartDetail Detail)>> VerifyAlgorithmChecksum(UploadBody.Local local, (int Number, long Offset, long Length) spec,
        PartDetail part, CoreChecksumAlgorithm algorithm, string expectedBase64)
        => (from content in local.Open(spec.Offset)
            from slice in use(() => new PartialWrapperStream(content, spec.Length))
            from hasher in use(() => CryptoUtilFactory.GetChecksumInstance(algorithm))
            from hash in IO.liftAsync(env => hasher.ComputeHashAsync(slice, env.Token))
            select Some((Number: spec.Number, Detail: part))
                .Filter(_ => string.Equals(Convert.ToBase64String(hash), expectedBase64, StringComparison.Ordinal))).Bracket();

    private static IO<Option<(int Number, PartDetail Detail)>> VerifyMd5Part(UploadBody.Local local, (int Number, long Offset, long Length) spec, PartDetail part) {
        if (part.ChecksumMD5 is { Length: > 0 } expectedBase64)
            return (from content in local.Open(spec.Offset)
                    from slice in use(() => new PartialWrapperStream(content, spec.Length))
                    from md5 in IO.liftVAsync(env => MD5.HashDataAsync(slice, env.Token))
                    select Some((Number: spec.Number, Detail: part))
                        .Filter(_ => string.Equals(Convert.ToBase64String(md5), expectedBase64, StringComparison.Ordinal))).Bracket();

        string? etag = part.ETag?.Trim('"');
        if (etag is not { Length: 32 } || etag.AsSpan().ContainsAnyExcept(s_hex))
            return IO.pure(Option<(int Number, PartDetail Detail)>.None);

        return (from content in local.Open(spec.Offset)
                from slice in use(() => new PartialWrapperStream(content, spec.Length))
                from md5 in IO.liftVAsync(env => MD5.HashDataAsync(slice, env.Token))
                select Some((Number: spec.Number, Detail: part))
                    .Filter(_ => string.Equals(Convert.ToHexStringLower(md5), etag, StringComparison.OrdinalIgnoreCase))).Bracket();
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
        Func<UploadBody, BlobHeaders, HashMap<DigestKind, ContentDigest>, IO<WriteOutcome<FileReceipt>>> sent)
        => source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => ContentDigest.Compute(digest, data.Span))
                .Bind(computed => sent(UploadBody.Of(data, Some($"bytes:{computed.ToValue()}:{data.Length}")), headers, HashMap((digest, computed)))),
            BlobSource.File { Path: var path } => (
                from file in use(store.Answered(path, IO.lift(() => File.OpenHandle(path, options: FileOptions.Asynchronous | FileOptions.RandomAccess))))
                from handleId in FilePublication.Identity(file, path)
                from opened in Stamp(file)
                from linkedId in store.Answered(path, FilePublication.Identity(path, follow: true))
                from same in guard<Error>(handleId.IsSome && handleId == linkedId, () => Fault.Of(DataReason.Corrupt, path))
                let sourceId = handleId.Match(
                    Some: id => string.Create(CultureInfo.InvariantCulture, $"file:{id.VolumeId}:{id.FileId}:{opened.Length}:{opened.Written.Ticks}"),
                    None: () => path.To())
                let body = UploadBody.Of(file, opened.Length, sourceId)
                from hashed in body.Open(0).Bind(content => store.Answered(path, Bucket.Digest(content, digest, opened.Length))).Bracket()
                from outcome in sent(
                    body,
                    headers with {
                        ContentType = headers.ContentType
                            || Some(AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(path.To()))).Filter(static type => type is not MediaTypeNames.Application.Octet),
                    },
                    HashMap((digest, hashed)))
                from afterId in Bucket.Found(store.Answered(path, FilePublication.Identity(path, follow: true)))
                from current in Stamp(file)
                from settled in (afterId.Flatten() == handleId && current == opened, outcome) switch {
                    (true, _) => IO.pure(unit),
                    (false, WriteOutcome<FileReceipt>.Deduplicated) => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path)),
                    (false, WriteOutcome<FileReceipt>.Created { Value: var receipt }) => store
                        .Delete(receipt.Key, receipt.Revision.Map(Precondition (held) => new Precondition.Matching(held)))
                        .Uninterrupted
                        .MapFail(refused => Fault.Of(DataReason.Corrupt, path) + refused)
                        .Bind(_ => IO.fail<Unit>(Fault.Of(DataReason.Corrupt, path))),
                }
                select outcome).Bracket(),
            BlobSource.Writer { Encode: var encode } => IO.lift(() => new SpillBuffer(store.WriterSpillBytes)).Using(spill =>
                from written in store.Answered(typeof(BlobSource.Writer), IO.lift(() => new DigestStream(spill, digest, leaveOpen: true))
                    .Using(hashing => encode(hashing).Bind(_ => hashing.Finish()).Map(hash => (Digest: hash, ByteCount: hashing.Position))))
                from body in store.Answered(typeof(BlobSource.Writer), IO.liftAsync(env => spill.ToBodyAsync(written.Digest, env.Token)))
                from outcome in sent(body, headers, HashMap((digest, written.Digest)))
                select outcome),
            BlobSource.Stored { Key: var key } => store.Head(key)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, key))))
                .Bind(held => store.Digested(held, digest))
                .Bind(held => sent(new UploadBody.Stored(held), headers.Over(held.Blob.Headers), held.Digests)),
        };

    private static IO<(long Length, DateTime Written)> Stamp(SafeFileHandle file)
        => IO.lift(() => (RandomAccess.GetLength(file), File.GetLastWriteTimeUtc(file)));
}

file sealed class SpillBuffer(int spillBytes) : Stream {
    private ArrayPoolBufferWriter<byte>? _memory = spillBytes > 0 ? new ArrayPoolBufferWriter<byte>(int.Min(spillBytes, 16 * 1024)) : null;
    private FileStream? _file;
    private string? _tempPath;
    private long _length;
    private int _disposed;

    public override bool CanRead => false;

    public override bool CanSeek => false;

    public override bool CanWrite => Volatile.Read(ref _disposed) is 0;

    public override long Length => _length;

    public override long Position { get => _length; set => throw new NotSupportedException(); }

    public override void Write(ReadOnlySpan<byte> buffer) {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
        if (buffer.IsEmpty)
            return;

        if (_file is not null) {
            _file.Write(buffer);
            _length += buffer.Length;
            return;
        }

        if (_memory is not null && (long)_memory.WrittenCount + buffer.Length <= spillBytes) {
            buffer.CopyTo(_memory.GetSpan(buffer.Length));
            _memory.Advance(buffer.Length);
            _length += buffer.Length;
            return;
        }

        SpillSync();
        _file?.Write(buffer);
        _length += buffer.Length;
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
        cancellationToken.ThrowIfCancellationRequested();
        if (buffer.IsEmpty)
            return;

        if (_file is not null) {
            await _file.WriteAsync(buffer, cancellationToken).ConfigureAwait(false);
            _length += buffer.Length;
            return;
        }

        if (_memory is not null && (long)_memory.WrittenCount + buffer.Length <= spillBytes) {
            buffer.Span.CopyTo(_memory.GetSpan(buffer.Length));
            _memory.Advance(buffer.Length);
            _length += buffer.Length;
            return;
        }

        await SpillAsync(cancellationToken).ConfigureAwait(false);
        if (_file is not null)
            await _file.WriteAsync(buffer, cancellationToken).ConfigureAwait(false);
        _length += buffer.Length;
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() => _file?.Flush();

    public override Task FlushAsync(CancellationToken cancellationToken)
        => _file is not null ? _file.FlushAsync(cancellationToken) : Task.CompletedTask;

    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    internal async Task<UploadBody.Local> ToBodyAsync(ContentDigest digest, CancellationToken cancellationToken) {
        string sourceId = string.Create(CultureInfo.InvariantCulture, $"staged:{digest.ToValue()}:{_length}");
        if (_file is not null) {
            await _file.FlushAsync(cancellationToken).ConfigureAwait(false);
            return UploadBody.Of(_file.SafeFileHandle, _length, sourceId);
        }

        return UploadBody.Of(_memory?.WrittenMemory ?? ReadOnlyMemory<byte>.Empty, Some(sourceId));
    }

    public override async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0) {
            _memory?.Dispose();
            _memory = null;
            if (_file is not null) {
                try {
                    await _file.DisposeAsync().ConfigureAwait(false);
                } finally {
                    _file = null;
                    DeleteTemp();
                }
            }
        }

        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        if (disposing && Interlocked.Exchange(ref _disposed, 1) is 0) {
            _memory?.Dispose();
            _memory = null;
            if (_file is not null) {
                try {
                    _file.Dispose();
                } finally {
                    _file = null;
                    DeleteTemp();
                }
            }
        }

        base.Dispose(disposing);
    }

    private void SpillSync() {
        (string path, FileStream file) = CreateTempFile();
        try {
            if (_memory is { WrittenCount: > 0 })
                file.Write(_memory.WrittenSpan);
            _memory?.Dispose();
            _memory = null;
            _tempPath = path;
            _file = file;
        } catch {
            file.Dispose();
            TryDelete(path);
            throw;
        }
    }

    private async ValueTask SpillAsync(CancellationToken cancellationToken) {
        (string path, FileStream file) = CreateTempFile();
        try {
            if (_memory is { WrittenCount: > 0 })
                await file.WriteAsync(_memory.WrittenMemory, cancellationToken).ConfigureAwait(false);
            _memory?.Dispose();
            _memory = null;
            _tempPath = path;
            _file = file;
        } catch {
            await file.DisposeAsync().ConfigureAwait(false);
            TryDelete(path);
            throw;
        }
    }

    private static (string Path, FileStream File) CreateTempFile() {
        string path = Path.GetTempFileName();
        try {
            FileStream file = new(path, new FileStreamOptions {
                Mode = FileMode.Open,
                Access = FileAccess.ReadWrite,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous | FileOptions.RandomAccess,
            });
            return (path, file);
        } catch {
            TryDelete(path);
            throw;
        }
    }

    private void DeleteTemp() {
        if (_tempPath is { } path) {
            _tempPath = null;
            TryDelete(path);
        }
    }

    private static void TryDelete(string path) {
        try {
            File.Delete(path);
        } catch (FileNotFoundException) {
        } catch (DirectoryNotFoundException) {
        }
    }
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
