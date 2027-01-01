using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using NodaTime;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.S3.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class RustFsFixture : ICollectionFixture<RustFs>;

internal static class Buckets {
    internal static IO<Instant> Now { get; } = IO.lift(TimeProvider.System.GetCurrentInstant);

    extension(RustFs server) {
        internal async Task<S3Address> BucketAsync(CancellationToken token)
            => new(new Uri(server.Client.Config.ServiceURL), await server.CreateBucketAsync(token), server.Client.Config.AuthenticationRegion, Some<AWSCredentials>(server.Credentials)) {
                Profile = S3Profile.Standard,
            };

        internal async Task<S3Address> VersionedBucketAsync(CancellationToken token) {
            S3Address address = await server.BucketAsync(token);
            _ = await server.Client.PutBucketVersioningAsync(new PutBucketVersioningRequest {
                BucketName = address.Bucket, VersioningConfig = new S3BucketVersioningConfig { Status = VersionStatus.Enabled },
            }, token);
            return address;
        }

        internal Task<PutObjectResponse> PutAsync(S3Address address, string key, string body, CancellationToken token)
            => server.Client.PutObjectAsync(new PutObjectRequest { BucketName = address.Bucket, Key = key, ContentBody = body, UseChunkEncoding = false }, token);
    }
}
