using System.Security.Cryptography;
using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.S3.Tests;

public sealed class PublicationTests(RustFs server, Fixtures fixtures) {
    [Fact]
    public async Task RecoveryKeepsAnAlreadyPublishedDestinationAndFinishesTheMissingCopiesInManifestOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        _ = await raw.PutBucketVersioningAsync(new PutBucketVersioningRequest {
            BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
        }, token);
        Guid stage = Guid.NewGuid();
        string pending;
        StageManifest batch;
        await using (Store writer = await address.Open(RustFs.Now).RunAsync(token)) {
            batch = await writer.Run(StagedSet.Prepare(stage, "work", [("a", "second"), ("b", "first")])).RunAsync(token);
            pending = batch.Entries[1].StagedKey;
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(batch.Entries[0].StagedKey), new BlobSource.Bytes("A"u8.ToArray()))).RunAsync(token);
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(pending), new BlobSource.Bytes("B"u8.ToArray()))).RunAsync(token);
            StageManifest sealedSet = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await writer.Run(sealedSet.Commit()).RunAsync(token);
        }

        GetObjectMetadataResponse published = await raw.GetObjectMetadataAsync(address.Bucket, "second", token);
        ListVersionsResponse history = await raw.ListVersionsAsync(address.Bucket, token);
        string decision = $"work/{stage:N}.decision.json";
        await Task.WhenAll(new[] { decision, pending }.Select(key => raw.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = address.Bucket, Key = key,
            VersionId = Assert.Single(history.Versions, version => version is { IsLatest: true, IsDeleteMarker: true }
                && string.Equals(version.Key, key, StringComparison.Ordinal)).VersionId,
        }, token)));
        _ = await raw.DeleteObjectAsync(address.Bucket, "first", token);
        await using Store recovery = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(0))).RunAsync(token);
        _ = await Expect.FailReasonAsync(recovery.Run(batch.Discard()), DataReason.PreconditionFailed);
        StageManifest recovered = Assert.Single(await recovery.Run(StagedSet.Recover("work", NodaTime.Duration.Zero,
            Some<Precondition>(new Precondition.Absent()))).RunAsync(token));
        StageState.Committed committed = Assert.IsType<StageState.Committed>(recovered.State);
        Assert.Equal(stage, recovered.StageId);
        Assert.Equal(["second", "first"], committed.Receipts.Select(static receipt => receipt.Key));
        Assert.Equal(published.ETag, Assert.Single(committed.Receipts[0].Revision.ToSeq()).To());
        Assert.Equal(SHA256.HashData("A"u8), committed.Receipts[0].Digest.Bytes.ToArray());
        Assert.Equal(SHA256.HashData("B"u8), committed.Receipts[1].Digest.Bytes.ToArray());
        using GetObjectResponse first = await raw.GetObjectAsync(address.Bucket, "first", token);
        Assert.Equal(first.ETag, Assert.Single(committed.Receipts[1].Revision.ToSeq()).To());
        using StreamReader reader = new(first.ResponseStream);
        Assert.Equal("B", await reader.ReadToEndAsync(token));
        Assert.Equal(published.VersionId, (await raw.GetObjectMetadataAsync(address.Bucket, "second", token)).VersionId);
        Assert.Equal(["first", "second"], (await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token))
            .S3Objects.Select(static item => item.Key), StringComparer.Ordinal);
    }

    public static TheoryData<Precondition> UnsupportedConditions
        => [
            new Precondition.Exists(), new Precondition.AtVersion(1), new Precondition.Matching(Revision.From("\"revision\"").ThrowIfFail()),
        ];

    [Theory]
    [MemberData(nameof(UnsupportedConditions), DisableDiscoveryEnumeration = true)]
    public async Task NeitherCommitNorRecoveryCanPromiseDestinationConditionsThatCopiesCannotEnforce(Precondition condition) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store writer = await address.Open(RustFs.Now).RunAsync(token);
        StageManifest batch = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("tile", "image")])).RunAsync(token);
        _ = Expect.FailedReason(writer.Check(batch.Commit(condition)), DataReason.Unsupported);
        _ = Expect.FailedReason(writer.Check(StagedSet.Recover("work", NodaTime.Duration.Zero, condition)), DataReason.Unsupported);
    }

    [Fact]
    public async Task RecoveryKeepsAnActiveStageAndDiscardsItWhenAbandonedAndOldEnough() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = (await server.BucketAsync(token)) with { StageLeaseDuration = TimeSpan.FromSeconds(6) };
        using AmazonS3Client raw = server.CreateClient();
        await using (Store writer = await address.Open(RustFs.Now).RunAsync(token)) {
            StageManifest stage = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("a", "page")])).RunAsync(token);
            _ = await raw.PutObjectAsync(new PutObjectRequest {
                BucketName = address.Bucket, Key = Assert.Single(stage.Entries).StagedKey, ContentBody = "pending", UseChunkEncoding = false,
            }, token);
            await using Store concurrent = await address.Open(RustFs.Now).RunAsync(token);
            await Task.Delay(address.StageLeaseDuration, TimeProvider.System, token);
            Assert.Empty(await concurrent.Run(StagedSet.Recover("work", NodaTime.Duration.Zero)).RunAsync(token));
            _ = await raw.GetObjectMetadataAsync(address.Bucket, stage.Entries[0].StagedKey, token);
        }

        ListObjectsV2Request list = new() { BucketName = address.Bucket };
        System.Collections.Generic.List<S3Object> initial = (await raw.ListObjectsV2Async(list, token)).S3Objects;
        Instant latest = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(initial.Max(static item => item.LastModified)).ToUniversalTime());
        NodaTime.Duration age = NodaTime.Duration.FromDays(1);
        await using Store recovery = await address.Open(IO.pure(latest + age)).RunAsync(token);
        _ = await recovery.Run(StagedSet.Recover("work", age + NodaTime.Duration.FromTicks(1))).RunAsync(token);
        Assert.Equal(initial.Select(static item => item.Key), (await raw.ListObjectsV2Async(list, token)).S3Objects.Select(static item => item.Key), StringComparer.Ordinal);
        Assert.Empty(await recovery.Run(StagedSet.Recover("work", age)).RunAsync(token));
        Assert.Empty((await raw.ListObjectsV2Async(list, token)).S3Objects ?? []);
    }

    [Fact]
    public async Task ReplacingOneSealedObjectPreventsEveryCopyAndLeavesTheStageDiscardable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        await using Store writer = await address.Open(RustFs.Now).RunAsync(token);
        StageManifest batch = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("x", "public/x"), ("y", "public/y")])).RunAsync(token);
        await Task.WhenAll(batch.Entries.Select(entry => raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = entry.StagedKey, ContentBody = "made", UseChunkEncoding = false,
        }, token)));
        StageManifest sealedSet = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = batch.Entries[1].StagedKey, ContentBody = "edit", UseChunkEncoding = false,
        }, token);
        _ = await Expect.FailReasonAsync(writer.Run(sealedSet.Commit()), DataReason.Corrupt);
        Assert.Empty((await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket, Prefix = "public/" }, token)).S3Objects ?? []);
        await using Store other = await address.Open(RustFs.Now).RunAsync(token);
        _ = await other.Run(batch.Discard()).RunAsync(token);
        Assert.Empty((await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token)).S3Objects ?? []);
    }

    [Fact]
    public async Task ResumingAnUploadCannotSpliceAnUnrelatedPartOfTheRightLengthIntoAContentAddressedFile() {
        CancellationToken token = TestContext.Current.CancellationToken;
        const int Part = 5 << 20;
        S3Address address = (await server.BucketAsync(token)) with { PartSizeBytes = Part };
        using AmazonS3Client raw = server.CreateClient();
        string file = await fixtures.PathAsync("render.bin");
        byte[] input = new byte[Part + 1];
        input[0] = 1;
        input[^1] = 2;
        await File.WriteAllBytesAsync(file, input, token);
        byte[] digest = SHA256.HashData(input);
        string key = $"frames/{Convert.ToHexStringLower(digest)}";
        InitiateMultipartUploadResponse upload = await raw.InitiateMultipartUploadAsync(new InitiateMultipartUploadRequest {
            BucketName = address.Bucket, Key = key,
        }, token);
        await using MemoryStream unrelated = new(new byte[Part]);
        _ = await raw.UploadPartAsync(new UploadPartRequest {
            BucketName = address.Bucket, Key = key, UploadId = upload.UploadId, PartNumber = 1,
            PartSize = Part, InputStream = unrelated, UseChunkEncoding = false,
        }, token);

        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        WriteOutcome<FileReceipt> outcome = await store.Run(Blob.Write(new BlobTarget.ContentAddressed("frames", DigestKind.Sha256),
            new BlobSource.File(FilePath.From(file).ThrowIfFail()))).RunAsync(token);
        using GetObjectResponse saved = await raw.GetObjectAsync(address.Bucket, key, token);
        Assert.Equal(digest, await SHA256.HashDataAsync(saved.ResponseStream, token));
        Assert.Equal(saved.ETag, Assert.Single(outcome.Value.Revision.ToSeq()).To());
        Assert.Empty((await raw.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket, Prefix = key }, token)).MultipartUploads ?? []);
    }

    [Fact]
    public async Task AContentAddressedWriteLeavesAnotherWritersUploadThatHasNoPartsYetInPlace() {
        CancellationToken token = TestContext.Current.CancellationToken;
        const int Part = 5 << 20;
        S3Address address = (await server.BucketAsync(token)) with { PartSizeBytes = Part };
        using AmazonS3Client raw = server.CreateClient();
        string file = await fixtures.PathAsync("frame.bin");
        byte[] input = new byte[Part + 1];
        input[0] = 3;
        input[^1] = 4;
        await File.WriteAllBytesAsync(file, input, token);
        string key = $"frames/{Convert.ToHexStringLower(SHA256.HashData(input))}";
        InitiateMultipartUploadResponse other = await raw.InitiateMultipartUploadAsync(new InitiateMultipartUploadRequest {
            BucketName = address.Bucket, Key = key,
        }, token);

        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        WriteOutcome<FileReceipt> outcome = await store.Run(Blob.Write(new BlobTarget.ContentAddressed("frames", DigestKind.Sha256),
            new BlobSource.File(FilePath.From(file).ThrowIfFail()))).RunAsync(token);
        _ = Assert.IsType<WriteOutcome<FileReceipt>.Created>(outcome);
        ListMultipartUploadsResponse pending = await raw.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket, Prefix = key }, token);
        Assert.Equal(other.UploadId, Assert.Single(pending.MultipartUploads).UploadId);
    }

    [Fact]
    public async Task DeduplicationCannotBlessUnlabelledBytesOfTheRightLengthAtTheWrongDigest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        byte[] input = "good"u8.ToArray();
        string key = $"objects/{Convert.ToHexStringLower(SHA256.HashData(input))}";
        PutObjectResponse existing = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = key, ContentBody = "evil", UseChunkEncoding = false,
        }, token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes(input))), DataReason.Corrupt);
        Assert.Equal(existing.ETag, (await raw.GetObjectMetadataAsync(address.Bucket, key, token)).ETag);
    }
}
