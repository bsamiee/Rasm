using Amazon;
using Amazon.Runtime;
using Amazon.S3;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Containers;
using Testcontainers.Xunit;
using Xunit.Sdk;

namespace Rasm.Testing.Containers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class RustFs : ContainerFixture<ContainerBuilder, IContainer> {
    private const ushort Port = 9000;

    private readonly Lazy<AmazonS3Client> _client;

    public BasicAWSCredentials Credentials { get; } = new(Guid.NewGuid().ToString("N"), Guid.NewGuid().ToString("N"));

    public RustFs(IMessageSink sink) : base(sink)
        => _client = new(() => new AmazonS3Client(Credentials, new AmazonS3Config {
            ServiceURL = new UriBuilder(Uri.UriSchemeHttp, Container.Hostname, Container.GetMappedPublicPort(Port)).Uri.AbsoluteUri,
            AuthenticationRegion = RegionEndpoint.USEast1.SystemName,
            ForcePathStyle = true,
            RequestChecksumCalculation = RequestChecksumCalculation.WHEN_REQUIRED,
            ResponseChecksumValidation = ResponseChecksumValidation.WHEN_REQUIRED,
        }));

    public AmazonS3Client Client => _client.Value;

    public async Task<string> CreateBucketAsync(CancellationToken token) {
        string bucket = $"suite-{Guid.NewGuid():N}";
        _ = await Client.PutBucketAsync(bucket, token).ConfigureAwait(false);
        return bucket;
    }

    protected override ContainerBuilder Configure() {
        ImmutableCredentials keys = Credentials.GetCredentials();
        return new ContainerBuilder(ContainerImages.Pinned("rustfs"))
            .WithPortBinding(Port, assignRandomHostPort: true)
            .WithTmpfsMount("/scratch")
            .WithEnvironment("RUSTFS_VOLUMES", "/scratch")
            .WithEnvironment("RUSTFS_CONSOLE_ENABLE", "false")
            .WithEnvironment("RUSTFS_CHECK_UPDATE", "false")
            .WithEnvironment("RUSTFS_ACCESS_KEY", keys.AccessKey)
            .WithEnvironment("RUSTFS_SECRET_KEY", keys.SecretKey)
            .WithWaitStrategy(Wait.ForUnixContainer().UntilHttpRequestIsSucceeded(static request => request.ForPort(Port).ForPath("/health/ready")));
    }

    protected override ValueTask DisposeAsyncCore() {
        if (_client.IsValueCreated)
            _client.Value.Dispose();
        return base.DisposeAsyncCore();
    }
}
