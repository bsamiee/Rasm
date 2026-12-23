using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Containers;
using NodaTime;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture<Fixtures>]

namespace Rasm.S3.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class RustFsFixture : ICollectionFixture<RustFs>;

public sealed class RustFs : IAsyncLifetime {
    private const int Port = 9000;
    private readonly IContainer _server;
    private readonly BasicAWSCredentials _credentials;

    public RustFs() {
        string access = Guid.NewGuid().ToString("N");
        string secret = Guid.NewGuid().ToString("N");
        _credentials = new BasicAWSCredentials(access, secret);
        _server = new ContainerBuilder(ContainerImages.Pinned("rustfs"))
            .WithPortBinding(Port, assignRandomHostPort: true)
            .WithTmpfsMount("/scratch")
            .WithEnvironment("RUSTFS_VOLUMES", "/scratch")
            .WithEnvironment("RUSTFS_CONSOLE_ENABLE", "false")
            .WithEnvironment("RUSTFS_CHECK_UPDATE", "false")
            .WithEnvironment("RUSTFS_ACCESS_KEY", access)
            .WithEnvironment("RUSTFS_SECRET_KEY", secret)
            .WithWaitStrategy(Wait.ForUnixContainer().UntilHttpRequestIsSucceeded(static request => request.ForPort(Port).ForPath("/health/ready")))
            .Build();
    }

    public static IO<Instant> Now { get; } = IO.lift(TimeProvider.System.GetCurrentInstant);

    private Uri Endpoint => new UriBuilder(Uri.UriSchemeHttp, _server.Hostname, _server.GetMappedPublicPort(Port)).Uri;

    public AmazonS3Client CreateClient()
        => new(_credentials, new AmazonS3Config {
            ServiceURL = Endpoint.AbsoluteUri,
            AuthenticationRegion = "us-east-1",
            ForcePathStyle = true,
            RequestChecksumCalculation = RequestChecksumCalculation.WHEN_REQUIRED,
            ResponseChecksumValidation = ResponseChecksumValidation.WHEN_REQUIRED,
        });

    public async Task<S3Address> BucketAsync(CancellationToken token) {
        using AmazonS3Client client = CreateClient();
        string bucket = $"suite-{Guid.NewGuid():N}";
        _ = await client.PutBucketAsync(new PutBucketRequest { BucketName = bucket }, token);
        return new S3Address(Endpoint, bucket, client.Config.AuthenticationRegion, Some<AWSCredentials>(_credentials)) {
            Conditions = Some(S3Conditions.PutAbsent | S3Conditions.PutMatching | S3Conditions.CopySource | S3Conditions.CompleteAbsent
                | S3Conditions.CompleteMatching | S3Conditions.ReadMatching | S3Conditions.DeleteMatching),
        };
    }

    public async ValueTask InitializeAsync() => await _server.StartAsync(TestContext.Current.CancellationToken);

    public ValueTask DisposeAsync() => _server.DisposeAsync();
}
