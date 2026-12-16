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
        using AmazonS3Client raw = server.CreateClient();
        BlobTarget.Named target = new("draft");
        PutObjectResponse original = await raw.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = target.Key, ContentBody = "original", UseChunkEncoding = false,
        }, token);
        Precondition match = new Precondition.Matching(Revision.From(original.ETag).ThrowIfFail());
        await using Store left = await address.Open(RustFs.Now).RunAsync(token);
        await using Store right = await address.Open(RustFs.Now).RunAsync(token);
        async Task<(byte[] Body, Fin<WriteOutcome<FileReceipt>> Result)> ReplaceAsync(Store store, byte[] body)
            => (body, await Expect.RunSafeAsync(store.Run(Blob.Write(target, new BlobSource.Bytes(body), when: match))));

        var attempts = await Fixtures.TogetherAsync(
            () => ReplaceAsync(left, "left"u8.ToArray()),
            () => ReplaceAsync(right, "right"u8.ToArray()));
        var winner = Assert.Single(attempts, static attempt => attempt.Result.IsSucc);
        _ = Expect.FailedReason(Assert.Single(attempts, static attempt => attempt.Result.IsFail).Result, DataReason.Conflict);
        using GetObjectResponse saved = await raw.GetObjectAsync(address.Bucket, target.Key, token);
        using MemoryStream bytes = new();
        await saved.ResponseStream.CopyToAsync(bytes, token);
        Assert.Equal(winner.Body, bytes.ToArray());
        Assert.Equal(saved.ETag, Assert.Single(winner.Result.ThrowIfFail().Value.Revision.ToSeq()).To());
    }

    [Fact]
    public async Task MatchingAnAbsentObjectReportsMissingInsteadOfAStaleRevision() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store store = await address.Open(RustFs.Now).RunAsync(TestContext.Current.CancellationToken);
        Precondition match = new Precondition.Matching(Revision.From("\"old\"").ThrowIfFail());
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named("missing"), new BlobSource.Bytes("new"u8.ToArray()),
            when: match)), DataReason.NotFound);
        using AmazonS3Client raw = server.CreateClient();
        Assert.Empty((await raw.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, TestContext.Current.CancellationToken)).S3Objects ?? []);
    }

    public static TheoryData<S3Conditions, int> Policies => new() { { S3Conditions.Verified, 1 }, { S3Conditions.Assumed, 0 } };

    [Theory]
    [MemberData(nameof(Policies))]
    public async Task ConcurrentFirstWritesShareOneProbeOnlyUnderVerifiedConditions(S3Conditions policy, int count) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        using AmazonS3Client raw = server.CreateClient();
        _ = await raw.PutBucketVersioningAsync(new PutBucketVersioningRequest {
            BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
        }, token);
        await using Store store = await (address with { Conditions = policy }).Open(RustFs.Now).RunAsync(token);
        Operation<WriteOutcome<FileReceipt>> create = Blob.Write(new BlobTarget.Named("item"), new BlobSource.Bytes("value"u8.ToArray()),
            when: Some<Precondition>(new Precondition.Absent()));
        var attempts = await Fixtures.TogetherAsync(() => Expect.RunSafeAsync(store.Run(create)), () => Expect.RunSafeAsync(store.Run(create)));
        _ = Assert.Single(attempts, static attempt => attempt.IsSucc);
        _ = Expect.FailedReason(Assert.Single(attempts, static attempt => attempt.IsFail), DataReason.Taken);
        _ = await Expect.FailReasonAsync(store.Run(create), DataReason.Taken);

        ListVersionsResponse versions = await raw.ListVersionsAsync(address.Bucket, token);
        var probes = versions.Versions.Where(static version => version.Key != "item").GroupBy(static version => version.Key).ToArray();
        Assert.Equal(count, probes.Length);
        Assert.All(probes, static probe => Assert.True(Assert.Single(probe, static version => version.IsLatest == true).IsDeleteMarker));
        _ = Assert.Single(versions.Versions, static version => version.Key == "item");
    }
}

public sealed class RefusalTests(RefusalServer server) : IClassFixture<RefusalServer> {
    private static readonly Precondition s_match = new Precondition.Matching(Revision.From("\"1\"").ThrowIfFail());
    private static readonly BlobSource s_body = new BlobSource.Bytes("new"u8.ToArray());

    public static TheoryData<string, Precondition, DataReason> Conflicts
        => new() {
            { "ConditionalRequestConflict", new Precondition.Absent(), DataReason.Taken },
            { "ConditionalRequestConflict", s_match, DataReason.Conflict },
            { "OperationAborted", s_match, DataReason.Unavailable },
        };

    [Theory]
    [MemberData(nameof(Conflicts), DisableDiscoveryEnumeration = true)]
    public async Task OnlyConditionalConflictsUseTheWriteConditionAndNeedNoHeadRequest(string code, Precondition condition, DataReason expected) {
        S3Address address = server.Address("conflicts") with { Conditions = S3Conditions.Assumed };
        await using Store store = await address.Open(RustFs.Now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named(code), s_body, when: condition)), expected);
    }

    [Fact]
    public async Task EnforcingCreateAloneDoesNotAuthorizeAReplacementOrDeletion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await server.Address("partial").Open(RustFs.Now).RunAsync(token);
        BlobTarget.Named target = new("protected");
        _ = await store.Run(Blob.Write(target, s_body, when: Some<Precondition>(new Precondition.Absent()))).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, s_body, when: s_match)), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Delete(target.Key, s_match)), DataReason.Unsupported);
        _ = Assert.Single(server.Replacements, key => key == target.Key);
    }

    [Fact]
    public async Task IgnoredCreateConditionsStayRefusedForNamedAndContentAddressedWritesAndStageMarkers() {
        await using Store store = await server.Address("ignored").Open(RustFs.Now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named("report"), s_body,
            when: Some<Precondition>(new Precondition.Absent()))), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("archive", DigestKind.Sha256), s_body)), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(Guid.NewGuid(), "stage", [("page", "report")])), DataReason.Unsupported);
        _ = Assert.Single(server.WritesForIgnoredConditions.Distinct(StringComparer.Ordinal));
    }

    [Fact]
    public async Task APartialDeleteFailureReportsEveryRefusalExceptAnAlreadyMissingKey() {
        await using Store store = await server.Address("bulk").Open(RustFs.Now).RunAsync(TestContext.Current.CancellationToken);
        Seq<string> keys = ["gone", "locked", "busy"];
        Error failure = await store.Run(keys.Traverse(static key => Blob.Delete(key)).As().In(new Scope.Batch())).RequireFailureAsync();
        var faults = failure.Failures<Fault<DataReason>>();
        Assert.Equal(2, faults.Count);
        Assert.True(DataReason.AccessDenied.IsCauseOf(failure));
        Assert.True(DataReason.Throttled.IsCauseOf(failure));
    }
}
