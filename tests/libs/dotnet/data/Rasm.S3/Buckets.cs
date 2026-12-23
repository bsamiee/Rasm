using Amazon.Runtime;
using Rasm.Testing.Containers;
using Xunit;

namespace Rasm.S3.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class RustFsFixture : ICollectionFixture<RustFs>;

internal static class Buckets {
    extension(RustFs server) {
        internal async Task<S3Address> BucketAsync(CancellationToken token)
            => new(new Uri(server.Client.Config.ServiceURL), await server.CreateBucketAsync(token), server.Client.Config.AuthenticationRegion, Some<AWSCredentials>(server.Credentials)) {
                Profile = S3Profile.Standard,
            };
    }
}
