using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Testing;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.S3.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<RustFsFixture>]
public sealed class ConditionTests(RustFs server) {
    private static readonly IO<Instant> s_now = IO.lift(TimeProvider.System.GetCurrentInstant);

    [Fact]
    public async Task OnlyOneWriterCanReplaceTheSameObjectVersion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        BlobTarget.Named target = new("draft");
        PutObjectResponse original = await server.Client.PutObjectAsync(new PutObjectRequest {
            BucketName = address.Bucket, Key = target.Key, ContentBody = "original", UseChunkEncoding = false,
        }, token);
        Precondition match = new Precondition.Matching(Revision.From(original.ETag).ThrowIfFail());
        await using Store left = await address.Open(s_now).RunAsync(token);
        await using Store right = await address.Open(s_now).RunAsync(token);
        async Task<(byte[] Body, Fin<WriteOutcome<FileReceipt>> Result)> ReplaceAsync(Store store, byte[] body)
            => (body, await Expect.RunSafeAsync(store.Run(Blob.Write(target, new BlobSource.Bytes(body), when: match))));

        (byte[] Body, Fin<WriteOutcome<FileReceipt>> Result)[] attempts = await Fixtures.TogetherAsync(
            () => ReplaceAsync(left, "left"u8.ToArray()),
            () => ReplaceAsync(right, "right"u8.ToArray()));
        (byte[] bytesWritten, Fin<WriteOutcome<FileReceipt>> result) = Assert.Single(attempts, static attempt => attempt.Result.IsSucc);
        _ = Expect.FailedReason(Assert.Single(attempts, static attempt => attempt.Result.IsFail).Result, StorageReason.Conflict);
        using GetObjectResponse saved = await server.Client.GetObjectAsync(address.Bucket, target.Key, token);
        await using MemoryStream bytes = new();
        await saved.ResponseStream.CopyToAsync(bytes, token);
        Assert.Equal(bytesWritten, bytes.ToArray());
        Assert.Equal(saved.ETag, Assert.Single(result.ThrowIfFail().Value.Revision.ToSeq()).To());
    }

    [Fact]
    public async Task MatchingAnAbsentObjectReportsMissingInsteadOfAStaleRevision() {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        await using Store store = await address.Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        Precondition match = new Precondition.Matching(Revision.From("\"old\"").ThrowIfFail());
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named("missing"), new BlobSource.Bytes("new"u8.ToArray()),
            when: match)), StorageReason.NotFound);
        Assert.Empty((await server.Client.ListObjectsV2Async(new ListObjectsV2Request { BucketName = address.Bucket }, TestContext.Current.CancellationToken)).S3Objects ?? []);
    }

    public static TheoryData<S3Conditions> Policies => [
        S3Conditions.PutAbsent,
        S3Conditions.PutAbsent | S3Conditions.PutMatching,
    ];

    [Theory]
    [MemberData(nameof(Policies))]
    public async Task OpeningUsesDeclaredConditionsWithoutWritingObjects(S3Conditions policy) {
        CancellationToken token = TestContext.Current.CancellationToken;
        S3Address address = await server.BucketAsync(token);
        _ = await server.Client.PutBucketVersioningAsync(new PutBucketVersioningRequest {
            BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
        }, token);
        await using Store store = await (address with { Conditions = Some(policy) }).Open(s_now).RunAsync(token);
        Assert.Empty((await server.Client.ListVersionsAsync(address.Bucket, token)).Versions ?? []);
        Operation<WriteOutcome<FileReceipt>> create = Blob.Write(new BlobTarget.Named("item"), new BlobSource.Bytes("value"u8.ToArray()),
            when: Some<Precondition>(new Precondition.Absent()));
        Fin<WriteOutcome<FileReceipt>>[] attempts = await Fixtures.TogetherAsync(() => Expect.RunSafeAsync(store.Run(create)), () => Expect.RunSafeAsync(store.Run(create)));
        _ = Assert.Single(attempts, static attempt => attempt.IsSucc);
        _ = Expect.FailedReason(Assert.Single(attempts, static attempt => attempt.IsFail), StorageReason.Taken);
        _ = await Expect.FailReasonAsync(store.Run(create), StorageReason.Taken);

        ListVersionsResponse versions = await server.Client.ListVersionsAsync(address.Bucket, token);
        Assert.Equal("item", Assert.Single(versions.Versions).Key);
    }
}

public sealed class RefusalTests(RefusalServer server) : IClassFixture<RefusalServer> {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));
    private static readonly Precondition s_match = new Precondition.Matching(Revision.From("\"1\"").ThrowIfFail());
    private static readonly BlobSource s_body = new BlobSource.Bytes("new"u8.ToArray());

    public static TheoryData<string, Precondition, StorageReason> Conflicts
        => new() {
            { "ConditionalRequestConflict", new Precondition.Absent(), StorageReason.Taken },
            { "ConditionalRequestConflict", s_match, StorageReason.Conflict },
            { "OperationAborted", s_match, StorageReason.Unavailable },
        };

    [Theory]
    [MemberData(nameof(Conflicts), DisableDiscoveryEnumeration = true)]
    public async Task OnlyConditionalConflictsUseTheWriteConditionAndNeedNoHeadRequest(string code, Precondition condition, StorageReason expected) {
        S3Address address = server.Address("conflicts");
        await using Store store = await address.Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named(code), s_body, when: condition)), expected);
    }

    [Fact]
    public async Task EnforcingCreateAloneDoesNotAuthorizeAReplacementOrDeletion() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await server.Address("partial").Open(s_now).RunAsync(token);
        BlobTarget.Named target = new("protected");
        _ = await store.Run(Blob.Write(target, s_body, when: Some<Precondition>(new Precondition.Absent()))).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(target, s_body, when: s_match)), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Delete(target.Key, s_match)), StorageReason.Unsupported);
        _ = Assert.Single(server.Replacements, key => string.Equals(key, target.Key, StringComparison.Ordinal));
    }

    [Fact]
    public async Task IgnoredCreateConditionsStayRefusedForNamedAndContentAddressedWritesAndStageMarkers() {
        await using Store store = await server.Address("ignored").Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.Named("report"), s_body,
            when: Some<Precondition>(new Precondition.Absent()))), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(Blob.Write(new BlobTarget.ContentAddressed("archive", DigestKind.Sha256), s_body)), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(StagedSet.Prepare(Guid.NewGuid(), "stage", [("page", "report")])), StorageReason.Unsupported);
        Assert.Empty(server.WritesForIgnoredConditions);
    }

    [Fact]
    public async Task APartialDeleteFailureReportsEveryRefusalExceptAnAlreadyMissingKey() {
        await using Store store = await server.Address("bulk").Open(s_now)
            .RunAsync(TestContext.Current.CancellationToken);
        Seq<string> keys = ["gone", "locked", "busy"];
        Error failure = await store.Run(keys.Traverse(static key => Blob.Delete(key)).As().In(new Scope.Batch())).RequireFailureAsync();
        Seq<Fault<StorageReason>> faults = failure.Failures<Fault<StorageReason>>();
        Assert.Equal(2, faults.Count);
        Assert.True(StorageReason.AccessDenied.IsCauseOf(failure));
        Assert.True(StorageReason.Throttled.IsCauseOf(failure));
    }
}
