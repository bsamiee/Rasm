using System.Net;
using Amazon.S3;
using Amazon.S3.Model;
using Rasm.Data.Files;
using Rasm.Data.S3;
using Rasm.Data.S3.Tests;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

[Collection<RustFsFixture>]
public sealed class ObjectBlobTests(RustFs server) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await server.BucketAsync(TestContext.Current.CancellationToken);

    protected override async Task<(DataReason Replace, DataReason Delete)> StaleConditionsAsync(StoreAddress address) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address bucket = Assert.IsType<S3Address>(address);
        using AmazonS3Client client = server.CreateClient();
        PutObjectRequest sample = new() { BucketName = bucket.Bucket, Key = "control", ContentBody = "before", UseChunkEncoding = false };
        PutObjectResponse previous = await client.PutObjectAsync(sample, token);
        sample.ContentBody = "after";
        _ = await client.PutObjectAsync(sample, token);
        sample.IfMatch = previous.ETag;
        sample.ContentBody = "later";
        Exception? put = await Record.ExceptionAsync(() => client.PutObjectAsync(sample, token));
        Exception? remove = await Record.ExceptionAsync(() => client.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = bucket.Bucket, Key = sample.Key, IfMatch = previous.ETag,
        }, token));
        static DataReason Refusal(Exception? fault)
            => fault switch {
                AmazonS3Exception { StatusCode: HttpStatusCode.PreconditionFailed } => DataReason.Conflict,
                null or AmazonS3Exception { StatusCode: HttpStatusCode.NotImplemented } => DataReason.Unsupported,
                _ => throw fault,
            };
        return (Refusal(put), Refusal(remove));
    }
}

[Collection<RustFsFixture>]
public sealed class ObjectStageTests(RustFs server) : StageTests {
    public static TheoryData<Precondition> UnsupportedConditions
        => [
            new Precondition.Exists(),
            new Precondition.Matching(Revision.From("prior").ThrowIfFail()),
            new Precondition.AtVersion(1),
        ];

    [Theory]
    [MemberData(nameof(UnsupportedConditions), DisableDiscoveryEnumeration = true)]
    public async Task ObjectPublicationAndRecoveryRefuseConditionsTheyCannotEnforceEvenBeforeASealExists(Precondition condition) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (StoreAddress address, _) = await WorkspaceAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(StagedSet.Recover("jobs", NodaTime.Duration.Zero, condition)), DataReason.Unsupported);
        StageManifest stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first")])).RunAsync(token);
        _ = Expect.FailedReason(store.Check(stage.Commit(condition)), DataReason.Unsupported);
    }

    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        S3Address address = await server.BucketAsync(TestContext.Current.CancellationToken);
        return (address, (key, bytes) => address.Use(Now, store => store.Run(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes(bytes))))
            .RunAsync(TestContext.Current.CancellationToken).AsTask());
    }
}
