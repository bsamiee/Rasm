using System.Text;
using Amazon.Runtime;
using Amazon.S3;
using DotNet.Testcontainers.Builders;
using DotNet.Testcontainers.Containers;
using NodaTime;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Rasm.Data.S3.Tests.RustFs))]
[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Data.S3.Tests;

public sealed class RustFs : IAsyncLifetime {
    private const int Port = 9000;
    private readonly IContainer _server = new ContainerBuilder("rustfs/rustfs:1.0.7")
        .WithPortBinding(Port, true)
        .WithWaitStrategy(Wait.ForUnixContainer().UntilHttpRequestIsSucceeded(request => request.ForPort(Port).ForPath("/health/ready")))
        .Build();

    public static IO<Instant> Now { get; } = IO.lift(SystemClock.Instance.GetCurrentInstant);

    private Uri Endpoint => new UriBuilder(Uri.UriSchemeHttp, _server.Hostname, _server.GetMappedPublicPort(Port)).Uri;

    private static BasicAWSCredentials Credentials { get; } = new("rustfsadmin", "rustfsadmin");

    public AmazonS3Client Client => new(Credentials, new AmazonS3Config {
        ServiceURL = Endpoint.AbsoluteUri,
        AuthenticationRegion = "us-east-1",
        ForcePathStyle = true,
        RequestChecksumCalculation = RequestChecksumCalculation.WHEN_REQUIRED,
        ResponseChecksumValidation = ResponseChecksumValidation.WHEN_REQUIRED,
    });

    public async Task<S3Address> BucketAsync(CancellationToken token) {
        using AmazonS3Client client = Client;
        string bucket = $"test-{Guid.NewGuid():N}";
        _ = await client.PutBucketAsync(bucket, token);
        return new S3Address(Endpoint, bucket, client.Config.AuthenticationRegion, Some<AWSCredentials>(Credentials));
    }

    public ValueTask InitializeAsync() => new(_server.StartAsync(TestContext.Current.CancellationToken));

    public ValueTask DisposeAsync() => _server.DisposeAsync();
}

public sealed class Garage : IAsyncLifetime {
    private const int Port = 3900;
    private readonly string _key = $"GK{Guid.NewGuid():N}"[..26];
    private readonly string _secret = $"{Guid.NewGuid():N}{Guid.NewGuid():N}";
    private readonly string _bucket = $"test-{Guid.NewGuid():N}";
    private readonly IContainer _server = new ContainerBuilder("dxflrs/garage:v2.6.0")
        .WithResourceMapping(Encoding.UTF8.GetBytes($"""
            metadata_dir = "/tmp/meta"
            data_dir = "/tmp/data"
            db_engine = "sqlite"
            replication_factor = 1
            rpc_bind_addr = "0.0.0.0:3901"
            rpc_public_addr = "127.0.0.1:3901"
            rpc_secret = "{Guid.NewGuid():N}{Guid.NewGuid():N}"
            [s3_api]
            s3_region = "garage"
            api_bind_addr = "0.0.0.0:{Port}"
            """), "/etc/garage.toml")
        .WithPortBinding(Port, true)
        .WithWaitStrategy(Wait.ForUnixContainer().UntilCommandIsCompleted("/garage", "status"))
        .Build();

    public S3Address Address => new(new UriBuilder(Uri.UriSchemeHttp, _server.Hostname, _server.GetMappedPublicPort(Port)).Uri,
        _bucket, "garage", Some<AWSCredentials>(new BasicAWSCredentials(_key, _secret)));

    public async ValueTask InitializeAsync() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await _server.StartAsync(token);
        string node = (await RunAsync("node", "id", "-q")).Split('@')[0];
        _ = await RunAsync("layout", "assign", "-z", "dc1", "-c", "1G", node);
        _ = await RunAsync("layout", "apply", "--version", "1");
        _ = await RunAsync("key", "import", "--yes", "-n", _bucket, _key, _secret);
        _ = await RunAsync("bucket", "create", _bucket);
        _ = await RunAsync("bucket", "allow", "--read", "--write", "--owner", "--key", _key, _bucket);

        async Task<string> RunAsync(params string[] args)
            => await _server.ExecAsync(["/garage", .. args], token) switch {
                { ExitCode: 0, Stdout: var output } => output.Trim(),
                var result => throw new InvalidOperationException(result.Stderr),
            };
    }

    public ValueTask DisposeAsync() => _server.DisposeAsync();
}
