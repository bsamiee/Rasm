using System.Security.Cryptography;
using Amazon.S3;
using Amazon.S3.Model;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.S3.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<RustFsFixture>]
public sealed class TransferTests(RustFs server) {
    [Fact(Timeout = 30_000)]
    public async Task CancellationInsideTheEncoderCannotPublishAPartialReplacement() {
        CancellationToken token = TestContext.Current.CancellationToken;
        byte[] partial = "partial"u8.ToArray();
        byte[] completed = "completed"u8.ToArray();
        S3Address address = (await server.BucketAsync(token)) with { WriterSpillBytes = partial.Length - 1 };
        using AmazonS3Client raw = server.CreateClient();
        BlobTarget.Named target = new("frame");
        PutObjectResponse original = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = target.Key, ContentBody = "prior", UseChunkEncoding = false,
        }, token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        BlobSource.Writer interrupted = new(output => IO.liftAsync(async env => {
            await output.WriteAsync(partial, env.Token);
            await stop.CancelAsync();
            env.Token.ThrowIfCancellationRequested();
            return unit;
        }));
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.Run(Blob.Write(target, interrupted)).RunAsync(stop.Token).AsTask());
        Assert.True(stop.IsCancellationRequested);
        Assert.Equal(original.ETag, (await raw.GetObjectMetadataAsync(address.Bucket, target.Key, token)).ETag);
        Assert.Empty((await raw.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket }, token)).MultipartUploads ?? []);
        BlobSource.Writer retried = new(output => IO.liftVAsync(async env => {
            await output.WriteAsync(completed, env.Token);
            return unit;
        }));
        WriteOutcome<FileReceipt> replacement = await store.Run(Blob.Write(target, retried)).RunAsync(token);
        Assert.Equal(ContentDigest.Compute(replacement.Value.Digest.Kind, completed), replacement.Value.Digest);
        using GetObjectResponse persisted = await raw.GetObjectAsync(address.Bucket, target.Key, token);
        Assert.Equal(completed.Length, persisted.ContentLength);
    }

    [Fact]
    public async Task ADeleteBatchLargerThanOneS3RequestReportsOnlyTheFirstDeleteInInputOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        string[] existing = [
            .. Enumerable.Range(0, 1001).Select(static i => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"frames/{i}")),
        ];
        await Parallel.ForEachAsync(existing.Append("keep"), token, async (key, cancel) =>
            _ = await raw.PutObjectAsync(new PutObjectRequest { BucketName = address.Bucket, Key = key, ContentBody = "x", UseChunkEncoding = false }, cancel));
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        Seq<string> requested = ["absent", .. existing, existing[0], "missing", existing[^1]];
        Seq<bool> results = await store.Run(requested.Traverse(static key => Blob.Delete(key)).As().In(new Scope.Batch())).RunAsync(token);
        Assert.Equal(Enumerable.Repeat(element: true, existing.Length).Prepend(element: false).Concat([false, false, false]), results.AsEnumerable());
        ListObjectsV2Response remaining = await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token);
        Assert.Equal("keep", Assert.Single(remaining.S3Objects).Key);
    }

    [Fact]
    public async Task UserMetadataCannotOverrideTheDigestEvenWithDifferentCasing() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        ContentDigest forged = ContentDigest.From(DigestKind.Sha256, SHA256.HashData("good"u8)).ThrowIfFail();
        BlobHeaders headers = new(Metadata: Map(($"Digest-{forged.Kind.Key}", forged.ToValue())));
        _ = Expect.FailedReason(store.Check(Blob.Write(new BlobTarget.Named("payload"),
            new BlobSource.Bytes("evil"u8.ToArray()), headers)), StorageReason.Invalid);
    }

    [Fact]
    public async Task VerifiedReadsRejectBytesThatDisagreeWithAnOtherwiseValidDigestHeader() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        ContentDigest digest = ContentDigest.From(DigestKind.Sha256, SHA256.HashData("good"u8)).ThrowIfFail();
        _ = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = "payload", ContentBody = "evil", UseChunkEncoding = false,
            Metadata = { [$"x-amz-meta-digest-{digest.Kind.Key}"] = digest.ToValue() },
        }, token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        Assert.Equal(Some(digest), Assert.Single((await store.Run(Blob.Head("payload")).RunAsync(token)).ToSeq()).Digest);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Read("payload",
            static (_, stream) => IO.liftVAsync(env => SHA256.HashDataAsync(stream, env.Token)), new BlobRead.Verified())), StorageReason.Corrupt);
    }

    [Fact]
    public async Task AbortingOneUploadDoesNotDiscardTheOtherWritersPartsForTheSameKey() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        InitiateMultipartUploadResponse[] uploads = await Task.WhenAll(Seq("one/frame", "one/frame", "two/frame").Select(key =>
            raw.InitiateMultipartUploadAsync(new InitiateMultipartUploadRequest { BucketName = address.Bucket, Key = key }, token)));
        await using MemoryStream part = new("keep"u8.ToArray());
        UploadPartResponse saved = await raw.UploadPartAsync(new UploadPartRequest {
            BucketName = address.Bucket, Key = uploads[1].Key, UploadId = uploads[1].UploadId, PartNumber = 1,
            PartSize = part.Length, InputStream = part, UseChunkEncoding = false,
        }, token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        Seq<(string Key, string UploadId, NodaTime.Instant InitiatedAt)> pending = await store.Run(S3Address.PendingUploads("one/")).RunAsync(token);
        Assert.Equal(uploads.Take(2).Select(static upload => upload.UploadId).Order(StringComparer.Ordinal),
            pending.Select(static upload => upload.UploadId).Order(StringComparer.Ordinal));
        _ = await store.Run(S3Address.AbortUpload(uploads[0].Key, uploads[0].UploadId)).RunAsync(token);
        _ = await raw.CompleteMultipartUploadAsync(new CompleteMultipartUploadRequest {
            BucketName = address.Bucket, Key = uploads[1].Key, UploadId = uploads[1].UploadId, PartETags = [new PartETag(1, saved.ETag)],
        }, token);
        ListMultipartUploadsResponse after = await raw.ListMultipartUploadsAsync(new ListMultipartUploadsRequest { BucketName = address.Bucket }, token);
        Assert.Equal(uploads[2].UploadId, Assert.Single(after.MultipartUploads).UploadId);
    }

    [Fact]
    public async Task APreSignedUploadCannotBeUsedForReadsOrChangeTheMeaningOfEscapedPathSegments() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        const string Key = "drafts/طرح +%2F#1.txt";
        Uri upload = await store.Run(Blob.Presign(Key, PresignMethod.Put, NodaTime.Duration.FromMinutes(5))).RunAsync(token);
        using HttpClient client = new();
        using StringContent body = new("private");
        using HttpResponseMessage put = await client.PutAsync(upload, body, token);
        _ = put.EnsureSuccessStatusCode();
        using HttpResponseMessage denied = await client.GetAsync(upload, token);
        Assert.Equal(System.Net.HttpStatusCode.Forbidden, denied.StatusCode);
        Uri download = await store.Run(Blob.Presign(Key, PresignMethod.Get, NodaTime.Duration.FromMinutes(5))).RunAsync(token);
        Assert.Equal("private", await client.GetStringAsync(download, token));
        Option<(long Length, string Text)> tail = await store.Run(Blob.Read(Key, static (meta, content) => IO.liftAsync(async env => {
            using StreamReader reader = new(content, leaveOpen: true);
            return (meta.ByteCount, await reader.ReadToEndAsync(env.Token));
        }), new BlobRead.Range(3, Some(20L)))).RunAsync(token);
        Assert.Equal(Some((7L, "vate")), tail);
        using AmazonS3Client raw = server.CreateClient();
        ListObjectsV2Response contents = await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token);
        Assert.Equal(Key, Assert.Single(contents.S3Objects).Key);
    }
}
