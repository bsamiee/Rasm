using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Containers;
using Rasm.Data.Files;
using Rasm.Data.S3;
using Xunit;

namespace Rasm.Data.Tests.Files;

[CollectionDefinition]
public sealed class ObjectCollection : ICollectionFixture<ObjectServer>;

public sealed class ObjectServer : IAsyncLifetime {
    private readonly IContainer _server = new ContainerBuilder("rustfs/rustfs:latest")
        .WithPortBinding(9000, true)
        .WithEnvironment("RUSTFS_VOLUMES", "/data")
        .WithWaitStrategy(Wait.ForUnixContainer().UntilHttpRequestIsSucceeded(static request => request.ForPort(9000).ForPath("/health")))
        .Build();

    private readonly BasicAWSCredentials _credentials = new("rustfsadmin", "rustfsadmin");

    public async ValueTask InitializeAsync() => await _server.StartAsync(TestContext.Current.CancellationToken);

    public ValueTask DisposeAsync() => _server.DisposeAsync();

    public async ValueTask<S3Address> BucketAsync() {
        Uri endpoint = new UriBuilder(Uri.UriSchemeHttp, _server.Hostname, _server.GetMappedPublicPort(9000)).Uri;
        S3Address address = new(endpoint, $"suite-{Guid.NewGuid():N}", "us-east-1", Some<AWSCredentials>(_credentials), Conditions: S3Conditions.Assumed);
        using AmazonS3Client client = new(_credentials, new AmazonS3Config {
            ServiceURL = endpoint.AbsoluteUri,
            AuthenticationRegion = address.Region,
            ForcePathStyle = true,
            RequestChecksumCalculation = address.Checksum,
        });
        _ = await client.PutBucketAsync(new PutBucketRequest { BucketName = address.Bucket }, TestContext.Current.CancellationToken);
        return address;
    }
}

[Collection<ObjectCollection>]
public sealed class ObjectBlobTests(ObjectServer server) : BlobTests {
    protected override async ValueTask<StoreAddress> AddressAsync() => await server.BucketAsync();
}

[Collection<ObjectCollection>]
public sealed class ObjectStageTests(ObjectServer server) : StageTests {
    protected override async ValueTask<(StoreAddress Address, Func<string, byte[], Task> Write)> WorkspaceAsync() {
        S3Address address = await server.BucketAsync();
        return (address, (key, bytes) => address.Use(Now, store => store.Run(Blob.Write(new BlobTarget.Named(key), new BlobSource.Bytes(bytes))))
            .RunAsync(TestContext.Current.CancellationToken).AsTask());
    }
}
