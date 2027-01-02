using System.IO.Hashing;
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
using Microsoft.Win32.SafeHandles;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal IO<Unit> BeforeCommit { get; init; } = unitIO;

    internal sealed record Local(long Length, Func<long, IO<Stream>> Open, Option<string> Path = default) : UploadBody(Length);
    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static Local Of(ReadOnlyMemory<byte> data)
        => new(data.Length, offset => useAsync(() => data[(int)offset..].AsStream()));

    internal static Local Of(string path, long length)
        => new(length, offset => useAsync(Stream () => new FileStream(path, new FileStreamOptions {
            Mode = FileMode.Open, Access = FileAccess.Read, Share = FileShare.Read,
            Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
        }) { Position = offset }), Some(path));

    internal static Local Of(SafeFileHandle handle, FilePath path, FileStamp stamp)
        => new(stamp.Length, offset => useAsync(() => {
            Stream view = handle.AsUnbufferedStream(FileAccess.Read);
            view.Position = offset;
            return view;
        })) {
            BeforeCommit = IO.lift(() => FileStamp.Of(handle, path)
                .Bind(current => Fault.Unless(stamp == current, StorageReason.Contended, path))),
        };

    internal static IO<T> Encode<TValue, T>(Bucket store, Func<Stream, IO<TValue>> encode, Func<Local, TValue, IO<T>> upload) {
        return IO.lift(store.CreateSpillDirectory).Using(
            folder => Buffered(Path.Join(folder.FullName, Path.GetRandomFileName())).Flatten(),
            static folder => IO.lift(() => folder.Delete(recursive: true)));

        IO<IO<T>> Buffered(string path)
            => store.WriterSpillBytes switch {
                0 => IO.lift(() => new FileStream(path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None,
                    BufferSize = 0, Options = FileOptions.Asynchronous | FileOptions.RandomAccess,
                })).Using(file => encode(file).Map(value => upload(Of(path, file.Length), value))),
                var threshold => IO.lift(() => new FileBufferingWriter(new FileBufferingWriter.Options { FileName = path, MemoryThreshold = threshold }))
                    .Using(writer => encode(writer).Bind(value => writer.TryGetWrittenContent(out ReadOnlyMemory<byte> data, out string? spill)
                        ? upload(Of(data), value).Map(IO.pure)
                        : IO.pure(upload(Of(spill, writer.Length), value)))),
            };
    }
}

internal sealed record MultipartSession(string UploadId, Option<ChecksumAlgorithm> Algorithm, Option<ChecksumType> ChecksumType, bool Owned,
    HashMap<int, PartDetail> Held = default);

internal sealed record UploadAttemptKey(string StorageKey, ContentDigest Digest, long ByteCount, BlobHeaders Headers);

internal sealed record S3Upload(Bucket Store, string Key, UploadBody Body, BlobHeaders Headers, HashMap<DigestKind, ContentDigest> Digests,
    Option<Precondition> When, Option<string> Provenance = default, Option<string> Continuation = default) {
    internal const long MinimumPartSize = 5L << 20;
    private const long MaximumPartSize = 5L << 30;
    private const int MaximumParts = 10_000;

    private static readonly Seq<(ChecksumAlgorithm Service, CoreChecksumAlgorithm Core, Func<PartDetail, string?> Read, Action<UploadPartRequest, string>? Supply)> s_checksums = [
        (ChecksumAlgorithm.CRC64NVME, CoreChecksumAlgorithm.CRC64NVME, static part => part.ChecksumCRC64NVME, null),
        (ChecksumAlgorithm.SHA256, CoreChecksumAlgorithm.SHA256, static part => part.ChecksumSHA256, null),
        (ChecksumAlgorithm.CRC32C, CoreChecksumAlgorithm.CRC32C, static part => part.ChecksumCRC32C, null),
        (ChecksumAlgorithm.CRC32, CoreChecksumAlgorithm.CRC32, static part => part.ChecksumCRC32, null),
        (ChecksumAlgorithm.SHA1, CoreChecksumAlgorithm.SHA1, static part => part.ChecksumSHA1, null),
        (ChecksumAlgorithm.SHA512, CoreChecksumAlgorithm.SHA512, static part => part.ChecksumSHA512, null),
        (ChecksumAlgorithm.XXHASH128, CoreChecksumAlgorithm.XXHASH128, static part => part.ChecksumXXHASH128, static (part, value) => part.ChecksumXXHASH128 = value),
        (ChecksumAlgorithm.XXHASH3, CoreChecksumAlgorithm.XXHASH3, static part => part.ChecksumXXHASH3, static (part, value) => part.ChecksumXXHASH3 = value),
        (ChecksumAlgorithm.XXHASH64, CoreChecksumAlgorithm.XXHASH64, static part => part.ChecksumXXHASH64, static (part, value) => part.ChecksumXXHASH64 = value),
        (ChecksumAlgorithm.MD5, CoreChecksumAlgorithm.MD5, static part => part.ChecksumMD5, static (part, value) => part.ChecksumMD5 = value),
    ];

    private string ContentType => Headers.ContentType.IfNone(() => AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(Key)));

    private (bool Single, S3Conditions Required) Transfer {
        get {
            (S3Conditions put, S3Conditions complete, S3Conditions copy, S3Conditions parts) = Conditions(When);
            return Body switch {
                UploadBody.Local when Single(Store, Body.Length, put, complete, Continuation.IsSome) => (true, put),
                UploadBody.Local => (false, complete),
                UploadBody.Stored when Body.Length <= PartLimit(Store.Profile) && Store.Has(copy) => (true, copy),
                UploadBody.Stored when Body.Length > 0 && Store.Has(parts) => (false, parts),
                UploadBody.Stored => (false, S3Conditions.ReadMatching),
            };
        }
    }

    private static bool Single(Bucket store, long length, S3Conditions put, S3Conditions complete, bool resume)
        => !resume && store.Has(put) && length <= (store.Has(complete) ? store.PartSize : PartLimit(store.Profile));

    private Seq<(int Number, long Offset, long Length)> Parts {
        get {
            long size = long.Max(Store.PartSize, (Body.Length - 1) / MaximumParts + 1);
            return toSeq(Enumerable.Sequence(0L, Body.Length - 1, size))
                .Map((offset, index) => (Number: index + 1, Offset: offset, Length: long.Min(size, Body.Length - offset)))
                .Strict();
        }
    }

    internal static long PartLimit(S3Profile profile) => profile is S3Profile.CloudflareR2 ? MaximumPartSize - MinimumPartSize : MaximumPartSize;

    private static (S3Conditions Put, S3Conditions Complete, S3Conditions Copy, S3Conditions CopyParts) Conditions(Option<Precondition> when) {
        S3Conditions complete = Required(S3Conditions.CompleteAbsent, S3Conditions.CompleteMatching);
        return (Required(S3Conditions.PutAbsent, S3Conditions.PutMatching), complete,
            S3Conditions.CopySource | Required(S3Conditions.CopyAbsent, S3Conditions.CopyMatching), S3Conditions.CopyPartSource | complete);

        S3Conditions Required(S3Conditions absent, S3Conditions matching)
            => when.Match(Some: condition => condition is Precondition.Absent ? absent : matching, None: static () => S3Conditions.None);
    }

    // --- [REQUESTS]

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
            ChecksumAlgorithm = Store.Algorithm,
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

    private TRequest Stamped<TRequest>(TRequest request, Func<TRequest, MetadataCollection> metadata) {
        MetadataCollection fields = metadata(request);
        Headers.Metadata.Iter(fields.Add);
        Digests.Values.Iter(digest => fields.Add(ObjectMetadata.Name(digest.Kind), digest.ToValue()));
        Provenance.Iter(value => fields.Add(ObjectMetadata.ProvenanceField, value));
        return request;
    }

    private IO<MultipartSession> Started(Option<UploadAttemptKey> attemptKey)
        => Store
            .Change(Key, (s3, token) => s3.InitiateMultipartUploadAsync(Stamped(new InitiateMultipartUploadRequest {
                BucketName = Store.Name,
                Key = Store.StorageKey(Key),
                ChecksumAlgorithm = Store.Algorithm,
                ChecksumType = Store.Algorithm == ChecksumAlgorithm.CRC64NVME ? ChecksumType.FULL_OBJECT : null,
                ContentType = ContentType,
                Headers = { ContentEncoding = Headers.ContentEncoding.ValueUnsafe() },
            }, static request => request.Metadata), token))
            .Map(response => new MultipartSession(response.UploadId, Optional(response.ChecksumAlgorithm) || Optional(Store.Algorithm),
                Optional(response.ChecksumType), Owned: true))
            .Bind(session => IO.lift(() => attemptKey.Iter(key => Store.TrackOwnedUpload(key, session))).Map(_ => session));

    private IO<PartETag> Part(MultipartSession upload, (int Number, long Offset, long Length) part) {
        return Body switch {
            UploadBody.Local local => local.Path.Match(
                Some: path => Uploaded(local, path, content: null),
                None: () => local.Open(part.Offset).Bind(content => Uploaded(local, path: null, content)).Bracket()),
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

        IO<PartETag> Uploaded(UploadBody.Local local, string? path, Stream? content) {
            UploadPartRequest request = new() {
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
            };
            return s_checksums.Find(row => row.Supply is not null && row.Service == request.ChecksumAlgorithm)
                .Traverse(row => Checksum(local, part, row.Core).Bind(bytes => IO.lift(() => row.Supply?.Invoke(request, Convert.ToBase64String(bytes)))))
                .As().Bind(_ => Store.Send(Key, (s3, token) => s3.UploadPartAsync(request, token)))
                .Map(static response => new PartETag(response, copyChecksums: true));
        }
    }

    private IO<Revision> Parted(Seq<(int Number, long Offset, long Length)> parts,
        MultipartSession upload)
        => from sent in parts.MapM(Store.Concurrency, part => upload.Held.Find(part.Number).Match(
               Some: static held => IO.pure<PartETag>(held), None: () => Part(upload, part)))
           from stable in Body.BeforeCommit
           from completed in Store.Change((Key, upload.UploadId), (s3, token) => s3.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
               BucketName = Store.Name,
               Key = Store.StorageKey(Key),
               UploadId = upload.UploadId,
               PartETags = [.. sent],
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

    internal IO<Revision> Sent() {
        (bool single, S3Conditions required) = Transfer;
        return IO.lift(Store.Requires(required)).Bind(_ => required is S3Conditions.ReadMatching && Body is UploadBody.Stored { Source: var source }
            ? UploadBody.Encode(Store,
                output => Store.Read(source.Blob.Key, new BlobRead(), Some(source.Blob.Revision), source.Version)
                    .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, source.Blob.Key))))
                    .Map(static opened => opened.Content)
                    .Using(input => IO.liftAsync(env => input.CopyToAsync(output, env.Token).ToUnit())),
                (local, _) => (this with { Body = local }).Sent())
            : (single ? Whole() : Multipart()) | @catch(PreconditionFailed, Conflict));
    }

    private IO<Revision> Conflict(Error error) => Store.Tested(Key, None).Bind(found => IO.fail<Revision>(found.IsSome ? error : Fault.Of(StorageReason.NotFound, Key, inner: error)));

    private bool PreconditionFailed(Error error)
        => When.Exists(static stated => stated is Precondition.Matching) && StorageReason.Conflict.IsCauseOf(error) && Bucket.IsHttp412(error);

    private IO<WriteOutcome<FileReceipt>> Shared(ContentDigest digest)
        => from allowed in IO.lift(Store.Requires(Transfer.Required))
           from present in Present(digest)
           from result in present.Match(Some: static outcome => IO.pure(outcome), None: () => Created(digest))
           select result;

    private IO<WriteOutcome<FileReceipt>> Created(ContentDigest digest) {
        bool single = Transfer.Single;
        return (Body is UploadBody.Local local && !single ? Multipart(Some((local, digest))) : Sent())
            .Map(revision => Outcome(digest, revision))
            | @catch(error => !StorageFailure.CanReplay(error) || StorageReason.Taken.IsCauseOf(error) || (!single && StorageReason.NotFound.IsCauseOf(error)), Winner);

        IO<WriteOutcome<FileReceipt>> Winner(Error error) => Present(digest).Bind(raced => IO.lift(raced.ToFin(error)));
    }

    private IO<Option<WriteOutcome<FileReceipt>>> Present(ContentDigest digest) {
        return Store.Head(Key).Bind(found => found.Traverse(Verified).As());

        IO<WriteOutcome<FileReceipt>> Verified(ObjectMetadata held)
            => (from same in IO.lift(Fault.Unless(held.Blob.ByteCount == Body.Length, StorageReason.Corrupt, Key))
                from verified in Store.Digested(held, digest.Kind)
                let receipt = new FileReceipt(Key, Body.Length, digest, Revision: verified.Blob.Revision) { Headers = Some(verified.Blob.Headers) }
                from matches in IO.lift(Fault.Unless(verified.Holds(receipt), StorageReason.Corrupt, Key))
                select receipt).Map(static receipt => new WriteOutcome<FileReceipt>(receipt, Deduplicated: true));
    }

    private WriteOutcome<FileReceipt> Outcome(ContentDigest digest, Revision revision)
        => new(new FileReceipt(Key, Body.Length, digest, Revision: revision) { Headers = Some(Headers with { ContentType = Some(ContentType) }) });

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

    private IO<Unit> Forget(Option<UploadAttemptKey> attempt) => IO.lift(() => attempt.Iter(Store.ForgetOwnedUpload));

    private IO<Unit> Abort(Option<UploadAttemptKey> attempt, MultipartSession session)
        => Store.Abort(Key, session.UploadId).Uninterrupted >> Forget(attempt);

    private IO<Unit> Release(MultipartSession upload, Option<UploadAttemptKey> attempt, Fin<Revision> result, CancellationToken token)
        => when(upload.Owned, result.Match(
            Succ: _ => Forget(attempt),
            Fail: error => when(StorageFailure.CanReplay(error) && (attempt.IsNone || token.IsCancellationRequested || Final(error)), Abort(attempt, upload)))).As();

    private static bool Final(Error error)
        => StorageReason.IsCancelled(error)
            || Seq(StorageReason.Contended, StorageReason.Taken, StorageReason.NotFound, StorageReason.Invalid, StorageReason.AccessDenied,
                StorageReason.Unsupported, StorageReason.Corrupt, StorageReason.Unreadable).Exists(reason => reason.IsCauseOf(error));

    private IO<MultipartSession> Candidate(UploadBody.Local local, Option<UploadAttemptKey> attempt, Seq<(int Number, long Offset, long Length)> parts) {
        string storageKey = Store.StorageKey(Key);
        return IO.lift(() => attempt.Bind(Store.FindOwnedUpload)).Bind(found => found.Match(
            Some: held => Inspect(held, () => Forget(attempt).Bind(_ => Foreign())),
            None: Foreign));

        IO<MultipartSession> Foreign()
            => Continuation.Match(
                Some: uploadId => Inspect(new MultipartSession(uploadId, None, None, Owned: false), Start),
                None: Start);

        IO<MultipartSession> Start() => Started(attempt);

        IO<MultipartSession> Inspect(MultipartSession session, Func<IO<MultipartSession>> missing)
            => Bucket.Found(Store.Pages(session.UploadId, pages => pages.ListParts(new ListPartsRequest {
                BucketName = Store.Name, Key = storageKey, UploadId = session.UploadId,
            }).Responses))
                .Bind(listed => listed.Match(Some: rows => Verified(rows, session), None: missing));

        IO<MultipartSession> Verified(Seq<ListPartsResponse> rows, MultipartSession session)
            => from declared in IO.pure(session with {
                Algorithm = rows.Choose(static response => Optional(response.ChecksumAlgorithm)).Head || session.Algorithm,
                ChecksumType = rows.Choose(static response => Optional(response.ChecksumType)).Head || session.ChecksumType,
            })
               from verified in rows.Bind(static response => toSeq(response.Parts ?? [])).MapM(Store.Concurrency,
                   part => VerifyPart(local, parts, part, declared.Algorithm))
               from selected in (session.Owned || !verified.IsEmpty) && verified.ForAll(static item => item.IsSome)
                   ? IO.pure(declared with { Held = toHashMap(verified.Somes()) })
                   : session.Owned ? Abort(attempt, session).Bind(_ => Start()) : Start()
               select selected;
    }

    private static IO<Option<(int Number, PartDetail Detail)>> VerifyPart(UploadBody.Local local, Seq<(int Number, long Offset, long Length)> parts,
        PartDetail part, Option<ChecksumAlgorithm> algorithm) {
        return (part.PartNumber, part.Size) switch {
            (int number, long size) when number > 0 && number <= parts.Count && parts[number - 1].Length == size => Verify(parts[number - 1]),
            _ => IO.pure(Option<(int Number, PartDetail Detail)>.None),
        };

        IO<Option<(int Number, PartDetail Detail)>> Verify((int Number, long Offset, long Length) spec)
            => s_checksums.Choose(row => Optional(row.Read(part)).Filter(text => text.Length > 0 && algorithm.ForAll(expected => row.Service == expected))
                    .Map(text => (row.Core, Expected: text))).Head.Match(
                Some: checksum => Checksum(local, spec, checksum.Core).Map(bytes => Some((spec.Number, part))
                    .Filter(_ => string.Equals(Convert.ToBase64String(bytes), checksum.Expected, StringComparison.Ordinal))),
                None: () => algorithm.IsNone && part.ETag?.Trim('"') is { Length: MD5.HashSizeInBytes * 2 } etag && etag.All(char.IsAsciiHexDigit)
                    ? Checksum(local, spec, CoreChecksumAlgorithm.MD5).Map(bytes => Some((spec.Number, part))
                        .Filter(_ => string.Equals(Convert.ToHexStringLower(bytes), etag, StringComparison.OrdinalIgnoreCase)))
                    : IO.pure(Option<(int Number, PartDetail Detail)>.None));
    }

    private static IO<byte[]> Checksum(UploadBody.Local local, (int Number, long Offset, long Length) part, CoreChecksumAlgorithm algorithm)
        => (from content in local.Open(part.Offset)
            from slice in use(() => new PartialWrapperStream(content, part.Length))
            from bytes in algorithm switch {
                CoreChecksumAlgorithm.MD5 => IO.liftVAsync(env => MD5.HashDataAsync(slice, env.Token)),
                CoreChecksumAlgorithm.XXHASH128 => Hashed<XxHash128>(slice),
                CoreChecksumAlgorithm.XXHASH3 => Hashed<XxHash3>(slice),
                CoreChecksumAlgorithm.XXHASH64 => Hashed<XxHash64>(slice),
                _ => use(() => CryptoUtilFactory.GetChecksumInstance(algorithm)).Bind(hasher => IO.liftAsync(env => hasher.ComputeHashAsync(slice, env.Token))),
            }
            select bytes).Bracket();

    private static IO<byte[]> Hashed<T>(Stream slice) where T : NonCryptographicHashAlgorithm, new()
        => IO.liftAsync(async env => {
            T hash = new();
            await hash.AppendAsync(slice, env.Token).ConfigureAwait(false);
            return hash.GetCurrentHash();
        });

    // --- [WRITES]

    internal static Fin<IO<WriteOutcome<FileReceipt>>> Write(Bucket store, BlobTarget target, BlobSource source, BlobHeaders headers,
        Option<Precondition> when, Option<string> continuation = default)
        => (target switch {
            BlobTarget.Named named => (store.ValidKey(named.Key), when.Stated)
                .Apply((valid, condition) => (Key: valid, When: condition, named.Digest))
                .As(),
            BlobTarget.ContentAddressed { Prefix: var prefix, Digest: var kind } => store.ValidKey(prefix)
                .Bind(valid => store.ValidKey(valid.TrimEnd('/')))
                .Map(root => (Key: root, When: WriteConditions.Absent, Digest: kind)),
        },
                source switch {
                    BlobSource.Stored { Key: var key } => store.ValidKey(key).Map(static _ => unit),
                    BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.PathWriter => unit,
                },
                ObjectMetadata.Validated(headers))
            .Apply((destination, _, effective) => Sourced(store, target, source, destination, effective, continuation))
            .As().Bind(identity);

    private static Fin<IO<WriteOutcome<FileReceipt>>> Sourced(Bucket store, BlobTarget target, BlobSource source,
        (string Key, Option<Precondition> When, DigestKind Digest) destination, BlobHeaders headers, Option<string> continuation) {
        (string key, Option<Precondition> when, DigestKind digest) = destination;
        (S3Conditions put, S3Conditions complete, S3Conditions copy, S3Conditions parts) = Conditions(when);
        bool upload = store.Has(complete) || (continuation.IsNone && store.Has(put));
        bool available = source is BlobSource.Stored
            ? store.Has(copy) || store.Has(parts) || (upload && store.Has(S3Conditions.ReadMatching))
            : upload;
        return Fault.Unless(available, StorageReason.Unsupported, (Bucket: store.Name, when)).Map(_ => source switch {
            BlobSource.Bytes { Data: var data } => IO
                .lift(() => ContentDigest.Compute(digest, data.Span))
                .Bind(computed => Send(UploadBody.Of(data), headers, HashMap((digest, computed)))),
            BlobSource.File { Path: var path } => FromFile(path, FileHeaders(path)),
            BlobSource.Writer { Encode: var encode } => store.Answered(typeof(BlobSource.Writer), Encoded(encode, headers)),
            BlobSource.PathWriter native => native.Use(path => FromFile(path, native.Suffix.IsSome ? FileHeaders(path) : headers),
                target is BlobTarget.Named named ? Some(named.Key) : None),
            BlobSource.Stored { Key: var stored } => store.Head(stored)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(StorageReason.NotFound, stored))))
                .Bind(held => store.Digested(held, digest))
                .Bind(held => Send(new UploadBody.Stored(held), headers.Over(held.Blob.Headers), held.Digests)),
        });

        IO<WriteOutcome<FileReceipt>> Send(UploadBody body, BlobHeaders merged, HashMap<DigestKind, ContentDigest> digests) {
            ContentDigest computed = digests[digest];
            return target switch {
                BlobTarget.Named => IO.lift(() => new S3Upload(store, key, body, merged, digests, when, Some(Guid.CreateVersion7().ToString("N"))))
                    .Bind(upload => upload.Sent().Map(revision => upload.Outcome(computed, revision))),
                BlobTarget.ContentAddressed => IO.lift(store.ValidKey($"{key}/{computed.Hex}"))
                    .Bind(address => new S3Upload(store, address, body, merged, digests, when, Continuation: continuation).Shared(computed)),
            };
        }

        IO<WriteOutcome<FileReceipt>> FromFile(FilePath path, BlobHeaders effective)
            => store.Answered(path, IO.lift(() => new FileStream(path, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan }))
                .Using(stream => IO.lift(() => FileStamp.Of(stream.SafeFileHandle, path))
                    .Bind(stamp => Single(store, stamp.Length, put, complete, continuation.IsSome)
                        ? Encoded(output => stamp.Held(path, IO.liftAsync(env => stream.CopyToAsync(output, env.Token).ToUnit())), effective)
                        : stamp.Held(path, ContentDigest.Compute(digest, stream, stamp.Length))
                            .Bind(hash => Send(UploadBody.Of(stream.SafeFileHandle, path, stamp), effective, HashMap((digest, hash)))))));

        BlobHeaders FileHeaders(FilePath path) => headers with {
            ContentType = headers.ContentType
                || Some(AmazonS3Util.MimeTypeFromExtension(Path.GetExtension(path.To()))).Filter(static type => type is not MediaTypeNames.Application.Octet),
        };

        IO<WriteOutcome<FileReceipt>> Encoded(Func<Stream, IO<Unit>> encode, BlobHeaders effective)
            => UploadBody.Encode(store,
                writer => IO.lift(() => new DigestStream(writer, digest, leaveOpen: true)).Using(hashing => encode(hashing).Bind(_ => hashing.Finish())),
                (body, written) => Send(body, effective, HashMap((digest, written))));
    }
}
