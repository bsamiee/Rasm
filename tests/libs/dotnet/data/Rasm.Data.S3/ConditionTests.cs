using System.Net;
using Amazon.S3;
using Amazon.S3.Model;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.S3.Tests;

public sealed class ConditionTests(RustFs server) {
    [Fact]
    public async Task OnlyOneWriterCanReplaceTheSameObjectVersion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.Client;
        PutObjectResponse original = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = "draft", ContentBody = "original", UseChunkEncoding = false,
        }, token);
        Precondition match = new Precondition.Matching(Revision.From(original.ETag).ThrowIfFail());
        await using Store left = await address.Open(RustFs.Now).RunAsync(token);
        await using Store right = await address.Open(RustFs.Now).RunAsync(token);
        TaskCompletionSource start = new(TaskCreationOptions.RunContinuationsAsynchronously);

        async Task<(byte[] Body, Fin<WriteOutcome<FileReceipt>> Result)> ReplaceAsync(Store store, byte[] body) {
            await start.Task.WaitAsync(token);
            return (body, await store.Run(Blob.Write(new BlobTarget.Named("draft"), new BlobSource.Bytes(body), when: match))
                .RunSafeAsync(EnvIO.New(token: token)));
        }

        var writes = new[] { ReplaceAsync(left, "left"u8.ToArray()), ReplaceAsync(right, "right"u8.ToArray()) };
        start.SetResult();
        var outcomes = await Task.WhenAll(writes);
        var winner = Assert.Single(outcomes, static attempt => attempt.Result.IsSucc);
        Expect.FailedReason(Assert.Single(outcomes, static attempt => attempt.Result.IsFail).Result, DataReason.Conflict);
        await Expect.FailReasonAsync(left.Run(Blob.Write(new BlobTarget.Named("missing"), new BlobSource.Bytes(winner.Body), when: match)), DataReason.NotFound);
        using GetObjectResponse saved = await raw.GetObjectAsync(address.Bucket, "draft", token);
        using MemoryStream bytes = new();
        await saved.ResponseStream.CopyToAsync(bytes, token);
        Assert.Equal(winner.Body, bytes.ToArray());
        Assert.Equal(Some(Revision.From(saved.ETag).ThrowIfFail()), winner.Result.ThrowIfFail().Value.Revision);
    }

    [Fact]
    public async Task StaleDeleteCannotRemoveAnObjectEvenWhenOnlyConditionalPutsAreSupported() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.Client;
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        WriteOutcome<FileReceipt> first = await store.Run(Blob.Write(new BlobTarget.Named("draft"), new BlobSource.Bytes("old"u8.ToArray()),
            when: Some<Precondition>(new Precondition.Absent()))).RunAsync(token);
        Revision stale = Assert.Single(first.Value.Revision.ToSeq());
        PutObjectResponse replacement = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = "draft", ContentBody = "new", UseChunkEncoding = false,
        }, token);
        _ = await raw.CopyObjectAsync(new CopyObjectRequest {
            SourceBucket = address.Bucket, DestinationBucket = address.Bucket, SourceKey = "draft", DestinationKey = "oracle",
        }, token);
        Exception? refusal = await Record.ExceptionAsync(() => raw.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = address.Bucket, Key = "oracle", IfMatch = stale.To(),
        }, token));
        DataReason expected = refusal switch {
            AmazonS3Exception { StatusCode: HttpStatusCode.PreconditionFailed } => DataReason.Conflict,
            null => DataReason.Unsupported,
            _ => throw refusal,
        };
        await Expect.FailReasonAsync(store.Run(Blob.Delete("draft", Some<Precondition>(new Precondition.Matching(stale)))), expected);
        Assert.Equal(replacement.ETag, (await raw.GetObjectMetadataAsync(address.Bucket, "draft", token)).ETag);
    }

    public static TheoryData<S3Conditions, int> Policies => new() { { S3Conditions.Verified, 1 }, { S3Conditions.Assumed, 0 } };

    [Theory]
    [MemberData(nameof(Policies))]
    public async Task ConditionalWritesLeaveOnlyOneDeletedProbePerVerifiedClient(S3Conditions policy, int count) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.Client;
        _ = await raw.PutBucketVersioningAsync(new PutBucketVersioningRequest {
            BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
        }, token);
        await using Store store = await (address with { Conditions = policy }).Open(RustFs.Now).RunAsync(token);
        Op<WriteOutcome<FileReceipt>> create = Blob.Write(new BlobTarget.Named("item"), new BlobSource.Bytes("value"u8.ToArray()),
            when: Some<Precondition>(new Precondition.Absent()));
        _ = await store.Run(create).RunAsync(token);
        await Expect.FailReasonAsync(store.Run(create), DataReason.Taken);

        ListVersionsResponse versions = await raw.ListVersionsAsync(address.Bucket, token);
        var probes = versions.Versions.Where(static version => version.Key != "item").GroupBy(static version => version.Key).ToArray();
        Assert.Equal(count, probes.Length);
        Assert.All(probes, static probe => Assert.True(Assert.Single(probe, static version => version.IsLatest == true).IsDeleteMarker));
        Assert.Single(versions.Versions, static version => version.Key == "item");
    }
}

public sealed class IgnoredConditionTests(Garage server) : IClassFixture<Garage> {
    [Fact]
    public async Task AServerThatIgnoresWriteConditionsCannotOverwriteExistingWorkOrCreateStageMarkers() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = server.Address;
        await using Store store = await address.Open(RustFs.Now).RunAsync(token);
        BlobTarget target = new BlobTarget.Named("report");
        BlobSource replacement = new BlobSource.Bytes("lost"u8.ToArray());
        _ = await store.Run(Blob.Write(target, new BlobSource.Bytes("kept"u8.ToArray()))).RunAsync(token);
        await Expect.FailReasonAsync(store.Run(Blob.Write(target, replacement, when: Some<Precondition>(new Precondition.Absent()))), DataReason.Unsupported);
        await Expect.FailReasonAsync(store.Run(Blob.Write(target, replacement,
            when: Some<Precondition>(new Precondition.Matching(Revision.From("\"0\"").ThrowIfFail())))), DataReason.Unsupported);
        await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(Guid.NewGuid(), "stage", [("page", "report")])), DataReason.Unsupported);
        using AmazonS3Client raw = new(address.Credentials.IfNone(() => throw new InvalidOperationException()), new AmazonS3Config {
            ServiceURL = address.Endpoint.AbsoluteUri, AuthenticationRegion = address.Region, ForcePathStyle = true,
        });
        Assert.Equal("report", Assert.Single((await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, token)).S3Objects).Key);
        using GetObjectResponse saved = await raw.GetObjectAsync(address.Bucket, "report", token);
        using StreamReader reader = new(saved.ResponseStream);
        Assert.Equal("kept", await reader.ReadToEndAsync(token));
    }
}
