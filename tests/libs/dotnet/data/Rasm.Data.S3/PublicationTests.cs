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
        using AmazonS3Client raw = server.Client;
        Guid stage = Guid.NewGuid();
        await using (Store writer = await address.Open(RustFs.Now).RunAsync(token)) {
            StageManifest batch = await writer.Run(StagedSet.Prepare(stage, "work", [("a", "second"), ("b", "first")])).RunAsync(token);
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(batch.Entries[0].StagedKey), new BlobSource.Bytes("A"u8.ToArray()))).RunAsync(token);
            _ = await writer.Run(Blob.Write(new BlobTarget.Named(batch.Entries[1].StagedKey), new BlobSource.Bytes("B"u8.ToArray()))).RunAsync(token);
            _ = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
            _ = await writer.Run(Blob.Write(new BlobTarget.Named("second"), new BlobSource.Stored(batch.Entries[0].StagedKey),
                new BlobHeaders(ContentType: "text/plain"))).RunAsync(token);
            _ = await raw.DeleteObjectAsync(address.Bucket, batch.Entries[0].StagedKey, token);
        }

        await using Store recovery = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(0))).RunAsync(token);
        StageManifest recovered = Assert.Single(await recovery.Run(StagedSet.Recover("work", NodaTime.Duration.Zero,
            Some<Precondition>(new Precondition.Absent()))).RunAsync(token));
        StageState.Committed committed = Assert.IsType<StageState.Committed>(recovered.State);
        Assert.Equal(stage, recovered.StageId);
        Assert.Equal(["second", "first"], committed.Receipts.Select(static receipt => receipt.Key));
        using GetObjectResponse first = await raw.GetObjectAsync(address.Bucket, "first", token);
        using StreamReader reader = new(first.ResponseStream);
        Assert.Equal("B", await reader.ReadToEndAsync(token));
        Assert.Equal("text/plain", (await raw.GetObjectMetadataAsync(address.Bucket, "second", token)).Headers.ContentType);
        Assert.Equal(["first", "second"], (await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token))
            .S3Objects.Select(static item => item.Key));
    }

    [Fact]
    public async Task ReplacingOneSealedObjectPreventsEveryCopyAndLeavesTheStageDiscardable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.Client;
        await using Store writer = await address.Open(RustFs.Now).RunAsync(token);
        StageManifest batch = await writer.Run(StagedSet.Prepare(Guid.NewGuid(), "work", [("x", "public/x"), ("y", "public/y")])).RunAsync(token);
        await Task.WhenAll(batch.Entries.Select(entry => raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = entry.StagedKey, ContentBody = "made", UseChunkEncoding = false,
        }, token)));
        StageManifest sealedSet = await writer.Run(batch.Seal(DigestKind.Sha256)).RunAsync(token);
        _ = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = batch.Entries[1].StagedKey, ContentBody = "edit", UseChunkEncoding = false,
        }, token);
        await Expect.FailReasonAsync(writer.Run(sealedSet.Commit()), DataReason.Corrupt);
        await using Store other = await address.Open(RustFs.Now).RunAsync(token);
        _ = await other.Run(batch.Discard()).RunAsync(token);
        Assert.Empty((await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token)).S3Objects ?? []);
    }

    [Fact]
    public async Task ResumingAnUploadCannotSpliceAnUnrelatedPartOfTheRightLengthIntoAContentAddressedFile() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = (await server.BucketAsync(token)) with { PartSizeBytes = 5L << 20 };
        using AmazonS3Client raw = server.Client;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string file = Path.Join(folder.FullName, "render.bin");
        int part = 5 << 20;
        byte[] input = RandomNumberGenerator.GetBytes(part + 1);
        await File.WriteAllBytesAsync(file, input, token);
        byte[] digest = SHA256.HashData(input);
        string key = $"frames/{Convert.ToHexStringLower(digest)}";
        InitiateMultipartUploadResponse upload = await raw.InitiateMultipartUploadAsync(new InitiateMultipartUploadRequest {
            BucketName = address.Bucket, Key = key,
        }, token);
        using MemoryStream unrelated = new(new byte[part]);
        _ = await raw.UploadPartAsync(new UploadPartRequest {
            BucketName = address.Bucket, Key = key, UploadId = upload.UploadId, PartNumber = 1,
            PartSize = part, InputStream = unrelated, UseChunkEncoding = false,
        }, token);

        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        _ = await store.Run(Blob.Write(new BlobTarget.ContentAddressed("frames", DigestKind.Sha256),
            new BlobSource.File(FilePath.From(file).ThrowIfFail()))).RunAsync(token);
        using GetObjectResponse saved = await raw.GetObjectAsync(address.Bucket, key, token);
        Assert.Equal(digest, await SHA256.HashDataAsync(saved.ResponseStream, token));
        Assert.Empty((await raw.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket, Prefix = key }, token)).MultipartUploads ?? []);
    }

    [Fact]
    public async Task DeduplicationCannotBlessUnlabelledBytesOfTheRightLengthAtTheWrongDigest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.Client;
        byte[] input = "good"u8.ToArray();
        string key = $"objects/{Convert.ToHexStringLower(SHA256.HashData(input))}";
        PutObjectResponse existing = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = key, ContentBody = "evil", UseChunkEncoding = false,
        }, token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("objects", DigestKind.Sha256),
            new BlobSource.Bytes(input))), DataReason.Corrupt);
        Assert.Equal(existing.ETag, (await raw.GetObjectMetadataAsync(address.Bucket, key, token)).ETag);
    }
}
