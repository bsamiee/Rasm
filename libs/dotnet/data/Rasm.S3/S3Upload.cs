using System.Buffers;
using System.Net.Mime;
using System.Security.Cryptography;
using Amazon.Runtime;
using Amazon.Runtime.Internal.Util;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Util;
using Amazon.Util;
using CommunityToolkit.HighPerformance;
using DotNext.IO;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, Func<long, IO<Stream>> Open, Option<string> Path = default) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static Local Of(ReadOnlyMemory<byte> data)
        => new(data.Length, offset => useAsync(() => data[(int)offset..].AsStream()));

    private static Local Of(string path, long length)
        => new(length, offset => useAsync(Stream () => new FileStream(path, new FileStreamOptions {
            Mode = FileMode.Open, Access = FileAccess.Read, Share = FileShare.Read,
            Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
        }) { Position = offset }), Some(path));

    internal static IO<T> Encode<T>(int threshold, DigestKind kind, Func<Stream, IO<Unit>> encode, Func<Local, ContentDigest, IO<T>> upload) {
        return IO.lift(() => Directory.CreateTempSubdirectory()).Using(
            folder => Buffered(Path.Join(folder.FullName, Path.GetRandomFileName())).Flatten(),
            static folder => IO.lift(() => folder.Delete(recursive: true)));

        IO<IO<T>> Buffered(string path)
            => threshold switch {
                0 => IO.lift(() => new FileStream(path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None,
                    BufferSize = 0, Options = FileOptions.Asynchronous | FileOptions.RandomAccess,
                })).Using(file => Written(file).Map(digest => upload(Of(path, file.Length), digest))),
                _ => IO.lift(() => new FileBufferingWriter(new FileBufferingWriter.Options { FileName = path, MemoryThreshold = threshold }))
                    .Using(writer => Written(writer).Bind(digest => writer.TryGetWrittenContent(out ReadOnlyMemory<byte> data, out string? spill)
                        ? upload(Of(data), digest).Map(IO.pure)
                        : IO.pure(upload(Of(spill, writer.Length), digest)))),
            };

        IO<ContentDigest> Written(Stream writer)
            => IO.lift(() => new DigestStream(writer, kind, leaveOpen: true)).Using(hashing => encode(hashing).Bind(_ => hashing.Finish()));
    }
}

internal sealed record S3Upload(Bucket Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests,
    Option<Precondition> When, Option<string> Provenance = default, Option<string> Continuation = default) {
    internal const long MinimumPartSize = 5L << 20;
    private const long MaximumPartSize = 5L << 30;
    private const int MaximumParts = 10_000;
    private static readonly SearchValues<char> s_hex = SearchValues.Create("0123456789abcdefABCDEF");

    private bool Single
        => Body switch {
            UploadBody.Local => Store.Has(Put) && Body.Length <= (Store.Has(Completion) ? Store.PartSize : PartLimit(Store.Profile)),
            UploadBody.Stored => Body.Length <= PartLimit(Store.Profile),
        };

    internal static long PartLimit(S3Profile profile) => profile is S3Profile.CloudflareR2 ? MaximumPartSize - MinimumPartSize : MaximumPartSize;

    private S3Conditions Put => Required(When, S3Conditions.PutAbsent, S3Conditions.PutMatching);

    private S3Conditions Completion => Required(When, S3Conditions.CompleteAbsent, S3Conditions.CompleteMatching);

    private S3Conditions Copy => S3Conditions.CopySource | Required(When, S3Conditions.CopyAbsent, S3Conditions.CopyMatching);

    private static S3Conditions Required(Option<Precondition> when, S3Conditions absent, S3Conditions matching)
        => when.Match(Some: condition => condition is Precondition.Absent ? absent : matching, None: static () => S3Conditions.None);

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
        Provenance.Iter(value => fields.Add(ObjectMetadata.ProvenanceField, value));
        return request;
    }

    internal IO<Revision> Whole()
        => (Body switch {
            UploadBody.Local { Open: var open } => (
                from content in open(0)
                from response in Store.Change(Key, (s3, token) => s3.PutObjectAsync(Stamped(new PutObjectRequest {
                    BucketName = Store.Name,
                    Key = Store.StorageKey(Key),
                    InputStream = content,
                    UseChunkEncoding = false,
                    ChecksumAlgorithm = Store.Algorithm,
                    IfMatch = When.IfMatch,
                    IfNoneMatch = When.IfNoneMatch,
                    ContentType = ContentType,
                    Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
                }, static request => request.Metadata), token), When.Refusal, Observed(static held => new PutObjectResponse {
                    ETag = held.Blob.Revision.To(), VersionId = held.Version.ValueUnsafe(),
                }))
                select (response.ETag, response.VersionId)).Bracket(),
            UploadBody.Stored { Source: var source } => Store
                .Change(Key, (s3, token) => s3.CopyObjectAsync(BuildCopyRequest(source), token), When.Refusal, Observed(static held => new CopyObjectResponse {
                    ETag = held.Blob.Revision.To(), VersionId = held.Version.ValueUnsafe(),
                }))
                .Map(static response => (response.ETag, response.VersionId))
                | @catch(error => When.Refusal.IsCauseOf(error) && Bucket.IsHttp412(error), error => CopyFailure(source.Blob, error)),
        })
            .Bind(held => Acknowledged(held.ETag, held.VersionId));

    private CopyObjectRequest BuildCopyRequest(ObjectMetadata source) {
        CopyObjectRequest request = Stamped(new CopyObjectRequest {
            SourceBucket = Store.Name,
            SourceKey = Store.StorageKey(source.Blob.Key),
            SourceVersionId = source.Version.ValueUnsafe(),
            DestinationBucket = Store.Name,
            DestinationKey = Store.StorageKey(Key),
            ETagToMatch = source.Blob.Revision.To(),
            MetadataDirective = S3MetadataDirective.REPLACE,
            ContentType = ContentType,
            ContentEncoding = Headers.ContentEncoding.ValueUnsafe(),
            IfMatch = Store.Profile is S3Profile.CloudflareR2 ? null : When.IfMatch,
            IfNoneMatch = Store.Profile is S3Profile.CloudflareR2 ? null : When.IfNoneMatch,
        }, static copy => copy.Metadata);
        (Store.Profile switch {
            S3Profile.CloudflareR2 => When.Bind(static precondition => precondition switch {
                Precondition.Matching { Revision: var revision } => Some((Name: "cf-copy-destination-if-match", Value: revision.To())),
                Precondition.Absent => Some((Name: "cf-copy-destination-if-none-match", Value: "*")),
                Precondition.Exists or Precondition.AtVersion => None,
            }),
            S3Profile.Standard or S3Profile.Compatible => Option<(string Name, string Value)>.None,
        }).Iter(field => request.Headers[field.Name] = field.Value);
        return request;
    }

    private IO<(string ETag, string VersionId)> CopyFailure(BlobMeta source, Error error)
        => Store.Tested(source.Key, None).Bind(again => IO.fail<(string ETag, string VersionId)>(again == Some(source.Revision)
            ? error
            : Fault.Of(StorageReason.Corrupt, source.Key, inner: error)));

    private IO<MultipartSession> Started(Option<UploadAttemptKey> attemptKey)
        => Store
            .Change(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Name,
                Key = Store.StorageKey(Key),
                ChecksumAlgorithm = Store.Algorithm,
                ChecksumType = Store.Algorithm is null ? null : ChecksumType.FULL_OBJECT,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Map(response => new MultipartSession(response.UploadId, Optional(response.ChecksumAlgorithm) || Optional(Store.Algorithm),
                Optional(response.ChecksumType), Owned: true))
            .Bind(session => IO.lift(() => attemptKey.Iter(key => Store.TrackOwnedUpload(key, session))).Map(_ => session));

    private IO<PartETag> Part(MultipartSession upload, (int Number, long Offset, long Length) part) {
        return Body switch {
            UploadBody.Local local => local.Path.Match(
                Some: path => Uploaded(path, content: null),
                None: () => local.Open(part.Offset).Bind(content => Uploaded(path: null, content)).Bracket()),
            UploadBody.Stored { Source: var source } => Store
                .Send(source.Blob.Key, (s3, token) => s3.CopyPartAsync(new CopyPartRequest {
                    SourceBucket = Store.Name,
                    SourceKey = Store.StorageKey(source.Blob.Key),
                    SourceVersionId = source.Version.ValueUnsafe(),
                    DestinationBucket = Store.Name,
                    DestinationKey = Store.StorageKey(Key),
                    UploadId = upload.UploadId,
                    PartNumber = part.Number,
                    FirstByte = part.Offset,
                    LastByte = part.Offset + part.Length - 1,
                    ETagToMatch = [source.Blob.Revision.To()],
                }, token), StorageReason.Corrupt)
                .Map(static response => new PartETag(response, copyChecksums: true)),
        };

        IO<PartETag> Uploaded(string? path, Stream? content)
            => Store.Send(Key, (s3, token) => s3.UploadPartAsync(new UploadPartRequest {
                BucketName = Store.Name,
                Key = Store.StorageKey(Key),
                UploadId = upload.UploadId,
                PartNumber = part.Number,
                PartSize = part.Length,
                IsLastPart = part.Offset + part.Length == Body.Length,
                FilePath = path,
                FilePosition = part.Offset,
                InputStream = content,
                UseChunkEncoding = false,
                ChecksumAlgorithm = upload.Algorithm.ValueUnsafe(),
            }, token)).Map(static response => new PartETag(response, copyChecksums: true));
    }

    private IO<Revision> Parted(Seq<(int Number, long Offset, long Length)> parts,
        MultipartSession upload)
        => from sent in Store.Bounded(parts.Filter(part => !upload.Held.ContainsKey(part.Number)), part => Part(upload, part))
           from completed in Store.Change((Key, upload.UploadId), (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
               BucketName = Store.Name,
               Key = Store.StorageKey(Key),
               UploadId = upload.UploadId,
               PartETags = [.. upload.Held.Values, .. sent],
               ChecksumType = upload.ChecksumType.ValueUnsafe(),
               MpuObjectSize = Body.Length,
               IfMatch = When.IfMatch,
               IfNoneMatch = When.IfNoneMatch,
           }, token), When.Refusal, Observed(static held => new CompleteMultipartUploadResponse {
               ETag = held.Blob.Revision.To(), VersionId = held.Version.ValueUnsafe(),
           }))
           from revision in Acknowledged(completed.ETag, completed.VersionId)
           select revision;

    private IO<Revision> Acknowledged(string? etag, string? version)
        => IO.lift(ObjectMetadata.Tag(Key, etag).MapFail(error => new StorageFailure(WriteDisposition.Committed, (Key, Version: version, ETag: etag), error)));

    private IO<Option<T>> Observed<T>(Func<ObjectMetadata, T> project)
        => Provenance.Match(
            Some: witness => Store.Head(Key).Map(found => found.Filter(held => held.Provenance == Some(witness) && held.Blob.ByteCount == Body.Length
                && Digests.Values.All(digest => held.Digests.Find(digest.Kind) == Some(digest))).Map(project)),
            None: static () => IO.pure(Option<T>.None));

    // --- [OUTCOMES]

    internal IO<Revision> Sent()
        => Body is UploadBody.Stored { Source: var source } && !Store.Has(Single ? Copy : S3Conditions.CopyPartSource | Completion)
            ? IO.lift(Store.Requires(S3Conditions.ReadMatching)).Bind(_ => UploadBody.Encode(Store.WriterSpillBytes, DigestKind.Xxh128,
                output => Store.Read(source.Blob.Key, new BlobRead.Full(), Some(source.Blob.Revision), source.Version)
                    .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, source.Blob.Key))))
                    .Map(static opened => opened.Content)
                    .Using(input => IO.liftAsync(env => input.CopyToAsync(output, env.Token).ToUnit())),
                (local, _) => (this with { Body = local }).Sent()))
            : IO.lift(Store.Requires(Single ? Body is UploadBody.Stored ? Copy : Put : Completion)).Bind(_ =>
                (Single ? Whole() : Multipart()) | @catch(PreconditionFailed, Conflict));

    private IO<Revision> Conflict(Error error) => Store.Tested(Key, None).Bind(found => IO.fail<Revision>(found.IsSome ? error : Fault.Of(StorageReason.NotFound, Key, inner: error)));

    private bool PreconditionFailed(Error error)
        => When.Exists(static stated => stated is Precondition.Matching) && StorageReason.Conflict.IsCauseOf(error) && Bucket.IsHttp412(error);

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => from allowed in IO.lift(Store.Requires(Body is UploadBody.Stored
               ? Store.Has(Single ? Copy : S3Conditions.CopyPartSource | Completion)
                   ? Single ? Copy : Completion
                   : S3Conditions.ReadMatching
               : Single && Continuation.IsNone ? Put : Completion))
           from present in Present(digest)
           from result in present.Match(Some: static outcome => IO.pure(outcome), None: () => Created(digest))
           select result;

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest) {
        return (Body is UploadBody.Local local && (!Single || Continuation.IsSome)
                ? Multipart(Some((local, digest)))
                : Sent())
            .Map(revision => Outcome(digest, revision))
            | @catch(error => !StorageFailure.CanReplay(error) || StorageReason.Taken.IsCauseOf(error) || (!Single && StorageReason.NotFound.IsCauseOf(error)), Winner);

        IO<WriteOutcome<FileReceipt>> Winner(Error error) => Present(digest).Bind(raced => IO.lift(raced.ToFin(error)));
    }

    private IO<Option<WriteOutcome<FileReceipt>>> Present(ContentDigest digest) {
        return Store.Head(Key).Bind(found => found.Traverse(Verified).As());

        IO<WriteOutcome<FileReceipt>> Verified(ObjectMetadata held)
            => (from same in IO.lift(Fault.Unless(held.Blob.ByteCount == Body.Length, StorageReason.Corrupt, Key))
                from verified in Store.Digested(held, digest.Kind)
                let receipt = new FileReceipt(Key, Body.Length, digest, Revision: verified.Blob.Revision) { Headers = Some(verified.Blob.Headers) }
                from matches in IO.lift(Fault.Unless(verified.Holds(receipt), StorageReason.Corrupt, Key))
                select receipt).Map<WriteOutcome<FileReceipt>>(static receipt => new WriteOutcome<FileReceipt>.Deduplicated(receipt));
    }

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision)
        => new WriteOutcome<FileReceipt>.Created(new FileReceipt(Key, Body.Length, digest, Revision: revision) { Headers = Some(Headers with { ContentType = Some(ContentType) }) });

    // --- [MULTIPART]

    private IO<Revision> Multipart(Option<(UploadBody.Local Local, ContentDigest Digest)> resume = default)
        => IO.lift(Fault.Unless(Body.Length > 0 && Body.Length <= (Store.Profile is S3Profile.CloudflareR2 ? (5L << 40) - MaximumPartSize : MaximumPartSize * MaximumParts),
                StorageReason.Invalid, (Key, Body.Length)))
            .Bind(_ => from token in IO.token
                       let parts = Parts
                       let attempt = resume.Map(r => new UploadAttemptKey(Store.StorageKey(Key), r.Digest, Body.Length, Headers with {
                           ContentType = Some(ContentType),
                           Metadata = toMap(toSeq(Headers.Metadata.Pairs).Map(static pair => (pair.Key.ToUpperInvariant(), pair.Value))),
                       }))
                       let transfer = resume.Map(r => Candidate(r.Local, attempt, parts)).IfNone(() => Started(None))
                           .Using(upload => Parted(parts, upload), (upload, result) => Release(upload, attempt, result, token))
                       from revision in attempt.Match(Some: key => Store.Uploading(key, transfer), None: () => transfer)
                       select revision);

    private IO<Unit> Forget(Option<UploadAttemptKey> attempt, MultipartSession session)
        => IO.lift(() => attempt.Iter(key => Store.ForgetOwnedUpload(key, session)));

    private IO<Unit> Abort(Option<UploadAttemptKey> attempt, MultipartSession session)
        => Store.Abort(Key, session.UploadId).Uninterrupted >> Forget(attempt, session);

    private IO<Unit> Release(MultipartSession upload, Option<UploadAttemptKey> attempt, Fin<Revision> result, CancellationToken token)
        => when(upload.Owned, result.Match(
            Succ: _ => Forget(attempt, upload),
            Fail: error => when(StorageFailure.CanReplay(error) && (attempt.IsNone || token.IsCancellationRequested || Final(error)), Abort(attempt, upload)))).As();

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
            => Continuation.Match(
                Some: uploadId => Inspect(new MultipartSession(uploadId, None, None, Owned: false), acceptEmpty: false)
                    .Bind(checkedUpload => checkedUpload.Valid.Map(IO.pure).IfNone(() => Started(attempt))),
                None: () => Started(attempt));

        IO<(bool Found, Option<MultipartSession> Valid)> Inspect(MultipartSession session, bool acceptEmpty)
            => Bucket.Found(Store.Pages(session.UploadId, pages => pages.ListParts(new ListPartsRequest {
                BucketName = Store.Name, Key = storageKey, UploadId = session.UploadId,
            }).Responses))
                .Bind(listed => listed.Match(
                    Some: rows => Verified(rows, session, acceptEmpty),
                    None: static () => IO.pure((false, Option<MultipartSession>.None))));

        IO<(bool Found, Option<MultipartSession> Valid)> Verified(Seq<ListPartsResponse> rows, MultipartSession session, bool acceptEmpty)
            => from declared in IO.pure(session with {
                Algorithm = rows.Choose(static response => Optional(response.ChecksumAlgorithm)).Head || session.Algorithm,
                ChecksumType = rows.Choose(static response => Optional(response.ChecksumType)).Head || session.ChecksumType,
            })
               from verified in Store.Bounded(rows.Bind(static response => toSeq(response.Parts ?? [])).Strict(),
                   part => VerifyPart(local, parts, part, declared.Algorithm))
               select (true, Some(declared with { Held = toHashMap(verified.Somes()) })
                   .Filter(_ => (acceptEmpty || !verified.IsEmpty) && verified.ForAll(static item => item.IsSome)));
    }

    private static IO<Option<(int Number, PartDetail Detail)>> VerifyPart(UploadBody.Local local, Seq<(int Number, long Offset, long Length)> parts,
        PartDetail part, Option<ChecksumAlgorithm> algorithm) {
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
                .Choose(row => Optional(row.Value).Filter(text => text.Length > 0 && algorithm.ForAll(expected => row.Service == expected))
                    .Map(text => (row.Algorithm, Expected: text)))
                .Head;
            return selected.Match(
                Some: checksum => Verified(
                    slice => use(() => CryptoUtilFactory.GetChecksumInstance(checksum.Algorithm))
                        .Bind(hasher => IO.liftAsync(env => hasher.ComputeHashAsync(slice, env.Token))).Bracket(),
                    bytes => string.Equals(Convert.ToBase64String(bytes), checksum.Expected, StringComparison.Ordinal), spec),
                None: () => (algorithm.IsNone, part.ChecksumMD5, part.ETag?.Trim('"')) switch {
                    (true, { Length: > 0 } expected, _) => Verified(Md5, bytes => string.Equals(Convert.ToBase64String(bytes), expected, StringComparison.Ordinal), spec),
                    (true, _, { Length: 32 } etag) when !etag.AsSpan().ContainsAnyExcept(s_hex)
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

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(Bucket store, BlobTarget target, BlobSource source, BlobHeaders headers,
        Option<Precondition> when, Option<string> continuation = default)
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
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Input or BlobSource.PathWriter => unit,
                },
                ObjectMetadata.Validated(headers))
            .Apply((destination, _, effective) => Available(store, source, destination.When, continuation.IsSome)
                .Map(_ => Sourced(store, source, destination.Digest, effective, (body, merged, digests) => {
                    ContentDigest digest = digests[destination.Digest];
                    return target switch {
                        BlobTarget.Named => IO.lift(static () => Guid.CreateVersion7().ToString("N"))
                            .Bind(operation => new S3Upload(store, destination.Key, body, merged, digests, destination.When, Some(operation)).Named(digest)),
                        BlobTarget.ContentAddressed => IO.lift(store.ValidKey($"{destination.Key}/{digest.Hex}"))
                            .Bind(key => new S3Upload(store, key, body, merged, digests, destination.When, Continuation: continuation).Shared(digest)),
                    };
                })))
            .As().Bind(identity);

    private static Fin<Unit> Available(Bucket store, BlobSource source, Option<Precondition> when, bool resume) {
        S3Conditions complete = Required(when, S3Conditions.CompleteAbsent, S3Conditions.CompleteMatching);
        bool upload = store.Has(complete) || (!resume && store.Has(Required(when, S3Conditions.PutAbsent, S3Conditions.PutMatching)));
        return Fault.Unless(source is BlobSource.Stored
            ? store.Has(S3Conditions.CopySource | Required(when, S3Conditions.CopyAbsent, S3Conditions.CopyMatching))
                || store.Has(S3Conditions.CopyPartSource | complete) || (upload && store.Has(S3Conditions.ReadMatching))
            : upload, StorageReason.Unsupported, (Bucket: store.Name, when));
    }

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
            BlobSource.Input { Open: var open } => Encoded(typeof(BlobSource.Input),
                output => open().Using(input => IO.liftAsync(env => input.CopyToAsync(output, env.Token).ToUnit())), headers),
            BlobSource.PathWriter native => IO.lift(() => Directory.CreateTempSubdirectory()).Using(
                folder => from name in IO.lift(() => Path.ChangeExtension(Path.GetRandomFileName(), native.Suffix.Map(static ext => ext.To()).ValueUnsafe()))
                          from path in IO.lift(FilePath.From(Path.Combine(folder.FullName, name)))
                          from written in FilePublication.WritePath(path, native.Write, FileWriteMode.CreateNew, Durability.Atomic, native.Suffix)
                          from uploaded in Sourced(store, new BlobSource.File(path), digest, headers, sent)
                          select uploaded,
                static folder => IO.lift(() => folder.Delete(recursive: true)).Uninterrupted),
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

internal sealed record MultipartSession(string UploadId, Option<ChecksumAlgorithm> Algorithm, Option<ChecksumType> ChecksumType, bool Owned,
    HashMap<int, PartDetail> Held = default);

internal sealed record UploadAttemptKey(string StorageKey, ContentDigest Digest, long ByteCount, BlobHeaders Headers);
