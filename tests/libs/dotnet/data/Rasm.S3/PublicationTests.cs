using System.Security.Cryptography;
using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Testing;
using Rasm.Testing.Containers;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.S3.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<RustFsFixture>]
public sealed class PublicationTests(RustFs server, Fixtures fixtures) {
    private static readonly IO<Instant> s_now = IO.lift(TimeProvider.System.GetCurrentInstant);

    [Fact]
    public async Task RecoveryKeepsAnAlreadyPublishedDestinationAndFinishesTheMissingCopiesInManifestOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        _ = await server.Client.PutBucketVersioningAsync(new PutBucketVersioningRequest {
            BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
        }, token);
        Guid stage = Guid.NewGuid();
        string pending;
        StageManifest batch;
        await using (Store writer = await address.Open(s_now).RunAsync(token)) {
            batch = await writer.Run(StagedSet.Prepare(stage, "work", [("a", "second"), ("b", "first")])).RunAsync(token);
            pending = batch.Entries[1].StagedKey;
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(batch.Entries[0].StagedKey), new BlobSource.Bytes("A"u8.ToArray()))).RunAsync(token);
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(pending), new BlobSource.Bytes("B"u8.ToArray()))).RunAsync(token);
            StageManifest sealedSet = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await writer.Run(sealedSet.Commit()).RunAsync(token);
        }

        GetObjectMetadataResponse published = await server.Client.GetObjectMetadataAsync(address.Bucket, "second", token);
        ListVersionsResponse history = await server.Client.ListVersionsAsync(address.Bucket, token);
        string decision = $"work/{stage:N}.decision.json";
        await Task.WhenAll(new[] { decision, pending }.Select(key => server.Client.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = address.Bucket, Key = key,
            VersionId = Assert.Single(history.Versions, version => version is { IsLatest: true, IsDeleteMarker: true }
                && string.Equals(version.Key, key, StringComparison.Ordinal)).VersionId,
        }, token)));
        _ = await server.Client.DeleteObjectAsync(address.Bucket, $"work/{stage:N}.completion.json", token);
        _ = await server.Client.DeleteObjectAsync(address.Bucket, "first", token);
        await using Store recovery = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(0))).RunAsync(token);
        _ = await Expect.FailReasonAsync(recovery.Run(batch.Discard()), StorageReason.PreconditionFailed);
        StageManifest recovered = Assert.Single(await recovery.Run(StagedSet.Recover("work", NodaTime.Duration.Zero,
            Some<Precondition>(new Precondition.Absent()))).RunAsync(token));
        StageState.Published committed = Assert.IsType<StageState.Published>(recovered.State);
        Assert.Equal(stage, recovered.StageId);
        Assert.Equal(["second", "first"], committed.Receipts.Select(static receipt => receipt.Key));
        Assert.Equal(published.ETag, Assert.Single(committed.Receipts[0].Revision.ToSeq()).To());
        Assert.Equal(SHA256.HashData("A"u8), committed.Receipts[0].Digest.Bytes.ToArray());
        Assert.Equal(SHA256.HashData("B"u8), committed.Receipts[1].Digest.Bytes.ToArray());
        using GetObjectResponse first = await server.Client.GetObjectAsync(address.Bucket, "first", token);
        Assert.Equal(first.ETag, Assert.Single(committed.Receipts[1].Revision.ToSeq()).To());
        using StreamReader reader = new(first.ResponseStream);
        Assert.Equal("B", await reader.ReadToEndAsync(token));
        Assert.Equal(published.VersionId, (await server.Client.GetObjectMetadataAsync(address.Bucket, "second", token)).VersionId);
        Assert.Equal(["first", "second"], (await recovery.Run(Blob.List()).RunAsync(token)).Select(static item => item.Key), StringComparer.Ordinal);
    }

    [Fact]
    public async Task RecoveryKeepsAnActiveStageAndDiscardsItWhenAbandonedAndOldEnough() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = (await server.BucketAsync(token)) with { StageLeaseDuration = TimeSpan.FromSeconds(6) };
        await using (Store writer = await address.Open(s_now).RunAsync(token)) {
            StageManifest stage = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("a", "page")])).RunAsync(token);
            _ = await server.Client.PutObjectAsync(new PutObjectRequest {
                BucketName = address.Bucket, Key = Assert.Single(stage.Entries).StagedKey, ContentBody = "pending", UseChunkEncoding = false,
            }, token);
            await using Store concurrent = await address.Open(s_now).RunAsync(token);
            await Task.Delay(address.StageLeaseDuration, TimeProvider.System, token);
            Assert.Empty(await concurrent.Run(StagedSet.Recover("work", NodaTime.Duration.Zero)).RunAsync(token));
            _ = await server.Client.GetObjectMetadataAsync(address.Bucket, stage.Entries[0].StagedKey, token);
        }

        ListObjectsV2Request list = new() { BucketName = address.Bucket };
        System.Collections.Generic.List<S3Object> initial = (await server.Client.ListObjectsV2Async(list, token)).S3Objects;
        Instant latest = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(initial.Max(static item => item.LastModified)).ToUniversalTime());
        NodaTime.Duration age = NodaTime.Duration.FromDays(1);
        await using Store recovery = await address.Open(IO.pure(latest + age)).RunAsync(token);
        _ = await recovery.Run(StagedSet.Recover("work", age + NodaTime.Duration.FromTicks(1))).RunAsync(token);
        Assert.Equal(initial.Select(static item => item.Key), (await server.Client.ListObjectsV2Async(list, token)).S3Objects.Select(static item => item.Key), StringComparer.Ordinal);
        Assert.Empty(await recovery.Run(StagedSet.Recover("work", age)).RunAsync(token));
        Assert.Empty((await server.Client.ListObjectsV2Async(list, token)).S3Objects ?? []);
    }

    [Fact]
    public async Task ReplacingOneSealedObjectPreventsEveryCopyAndLeavesTheStageDiscardable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store writer = await address.Open(s_now).RunAsync(token);
        StageManifest batch = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("x", "public/x"), ("y", "public/y")])).RunAsync(token);
        await Task.WhenAll(batch.Entries.Select(entry => server.Client.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = entry.StagedKey, ContentBody = "made", UseChunkEncoding = false,
        }, token)));
        StageManifest sealedSet = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await server.Client.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = batch.Entries[1].StagedKey, ContentBody = "edit", UseChunkEncoding = false,
        }, token);
        _ = await Expect.FailReasonAsync(writer.Run(sealedSet.Commit()), StorageReason.Corrupt);
        Assert.Empty((await server.Client.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket, Prefix = "public/" }, token)).S3Objects ?? []);
        await using Store other = await address.Open(s_now).RunAsync(token);
        _ = await other.Run(batch.Discard()).RunAsync(token);
        Assert.Empty((await server.Client.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token)).S3Objects ?? []);
    }

    [Theory]
    [InlineData(0, false)]
    [InlineData(1, false)]
    [InlineData(5 << 20, false)]
    [InlineData(5 << 20, true)]
    public async Task AContentAddressedWriteResumesOnlyAnUploadWhosePartsMatch(int otherSize, bool matches) {
        CancellationToken token = TestContext.Current.CancellationToken;
        const int Part = 5 << 20;
        S3Address address = (await server.BucketAsync(token)) with { PartSizeBytes = Part };
        string file = await fixtures.PathAsync("render.bin");
        byte[] input = new byte[Part + 1];
        input[0] = 1;
        input[^1] = 2;
        await File.WriteAllBytesAsync(file, input, token);
        byte[] digest = SHA256.HashData(input);
        string key = $"frames/{Convert.ToHexStringLower(digest)}";
        InitiateMultipartUploadResponse upload = await server.Client.InitiateMultipartUploadAsync(new InitiateMultipartUploadRequest {
            BucketName = address.Bucket, Key = key,
        }, token);
        await using MemoryStream part = new(matches ? input : new byte[otherSize], 0, otherSize);
        _ = await (otherSize > 0
            ? server.Client.UploadPartAsync(new UploadPartRequest {
                BucketName = address.Bucket, Key = key, UploadId = upload.UploadId, PartNumber = 1,
                PartSize = otherSize, InputStream = part, UseChunkEncoding = false,
            }, token)
            : Task.FromResult(new UploadPartResponse()));

        await using Store store = await address.Open(s_now).RunAsync(token);
        WriteOutcome<FileReceipt> outcome = await store.Run(S3Address.ResumeUpload(upload.UploadId, new BlobTarget.ContentAddressed("frames", DigestKind.Sha256),
            new BlobSource.File(FilePath.From(file).ThrowIfFail()), new BlobHeaders())).RunAsync(token);
        using GetObjectResponse saved = await server.Client.GetObjectAsync(address.Bucket, key, token);
        Assert.Equal(digest, await SHA256.HashDataAsync(saved.ResponseStream, token));
        Assert.Equal(saved.ETag, Assert.Single(outcome.Value.Revision.ToSeq()).To());
        _ = Assert.IsType<WriteOutcome<FileReceipt>.Created>(outcome);
        ListMultipartUploadsResponse pending = await server.Client.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket, Prefix = key }, token);
        Assert.Equal(matches ? [] : [upload.UploadId], (pending.MultipartUploads ?? []).Select(static item => item.UploadId), StringComparer.Ordinal);
    }

    [Fact]
    public async Task DeduplicationCannotBlessUnlabelledBytesOfTheRightLengthAtTheWrongDigest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        byte[] input = "good"u8.ToArray();
        string key = $"objects/{Convert.ToHexStringLower(SHA256.HashData(input))}";
        PutObjectResponse existing = await server.Client.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = key, ContentBody = "evil", UseChunkEncoding = false,
        }, token);
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes(input))), StorageReason.Corrupt);
        Assert.Equal(existing.ETag, (await server.Client.GetObjectMetadataAsync(address.Bucket, key, token)).ETag);
    }
}
