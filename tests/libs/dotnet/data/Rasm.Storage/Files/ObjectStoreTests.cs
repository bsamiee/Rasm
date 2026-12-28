using System.Net;
using Amazon.S3;
using Amazon.S3.Model;
using Rasm.S3;
using Rasm.Storage.Files;
using Rasm.Testing;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class RustFsFixture : ICollectionFixture<RustFs>;

file static class Buckets {
    extension(RustFs server) {
        internal async Task<S3Address> BucketAsync()
            => S3Address.Borrow(server.Client, await server.CreateBucketAsync(TestContext.Current.CancellationToken)) with {
                Conditions = Some(S3Conditions.PutAbsent | S3Conditions.PutMatching | S3Conditions.CopySource | S3Conditions.CompleteAbsent
                    | S3Conditions.CompleteMatching | S3Conditions.ReadMatching | S3Conditions.DeleteMatching),
            };
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<RustFsFixture>]
public sealed class ObjectBlobTests(RustFs server) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await server.BucketAsync();

    protected override async Task<(StorageReason Replace, StorageReason Delete)> StaleConditionsAsync(StoreAddress address) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address bucket = Assert.IsType<S3Address>(address);
        PutObjectRequest sample = new() { BucketName = bucket.Bucket, Key = "control", ContentBody = "before", UseChunkEncoding = false };
        PutObjectResponse previous = await server.Client.PutObjectAsync(sample, token);
        sample.ContentBody = "after";
        _ = await server.Client.PutObjectAsync(sample, token);
        sample.IfMatch = previous.ETag;
        sample.ContentBody = "later";
        Exception? put = await Record.ExceptionAsync(() => server.Client.PutObjectAsync(sample, token));
        Exception? remove = await Record.ExceptionAsync(() => server.Client.DeleteObjectAsync(new DeleteObjectRequest {
            BucketName = bucket.Bucket, Key = sample.Key, IfMatch = previous.ETag,
        }, token));
        static StorageReason Refusal(Exception? fault)
            => fault switch {
                AmazonS3Exception { StatusCode: HttpStatusCode.PreconditionFailed } => StorageReason.Conflict,
                null or AmazonS3Exception { StatusCode: HttpStatusCode.NotImplemented } => StorageReason.Unsupported,
                _ => throw fault,
            };
        return (Refusal(put), Refusal(remove));
    }
}

[Collection<RustFsFixture>]
public sealed class ObjectStageTests(RustFs server) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        S3Address address = await server.BucketAsync();
        return (address, (key, bytes) => address.Use(Now, store => store.Run(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes(bytes))))
            .RunAsync(TestContext.Current.CancellationToken).AsTask());
    }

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
        _ = Expect.FailedReason(store.Check(StagedSet.Recover("jobs", NodaTime.Duration.Zero, condition)), StorageReason.Unsupported);
        StageManifest stage = await store.Run(StagedSet.Prepare(Guid.NewGuid(), "jobs", [("a", "first")])).RunAsync(token);
        _ = Expect.FailedReason(store.Check(stage.Commit(condition)), StorageReason.Unsupported);
    }
}
