using System.Text;
using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
using Rasm.S3.Objects;
using Rasm.S3.Publication;
using Rasm.S3.Transfers;
using Rasm.Storage.Files;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum S3Conditions {
    None = 0,
    PutAbsent = 1 << 0,
    PutMatching = 1 << 1,
    CopySource = 1 << 2,
    CopyAbsent = 1 << 3,
    CopyMatching = 1 << 4,
    CompleteAbsent = 1 << 5,
    CompleteMatching = 1 << 6,
    ReadMatching = 1 << 7,
    DeleteMatching = 1 << 8,
    DeleteManyMatching = 1 << 9,
    CopyPartSource = 1 << 10,
}

public enum S3Profile {
    Standard,
    CloudflareR2,
    Compatible,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record S3Address(Uri Endpoint, string Bucket, string? Region, Option<AWSCredentials> Credentials = default) : StoreAddress {
    public Option<string> Prefix { get; init; }

    public Option<IAmazonS3> Client { get; init; }

    public S3Profile Profile { get; init; } = S3Profile.Compatible;

    public Option<S3Conditions> Conditions { get; init; }

    public bool OrderedListing { get; init; } = true;

    public Option<long> PartSizeBytes { get; init; }

    public Option<int> ConcurrentServiceRequests { get; init; }

    public int WriterSpillBytes { get; init; } = 1 << 20;

    public bool ParallelDownloads { get; init; }

    public Option<Action<AmazonS3Config>> ConfigureClient { get; init; }

    public TimeSpan StageLeaseDuration { get; init; } = TimeSpan.FromMinutes(1);

    public static S3Address Borrow(IAmazonS3 client, string bucket, Option<string> prefix = default, S3Profile profile = S3Profile.Compatible) {
        Amazon.Runtime.Endpoints.Endpoint resolved = client.DetermineServiceOperationEndpoint(new ListObjectsV2Request { BucketName = bucket });
        string? region = client.Config.AuthenticationRegion is { Length: > 0 } auth
            ? auth
            : resolved.AuthSchemes?.FirstOrDefault()?.SigningRegion ?? client.Config.RegionEndpoint?.SystemName;
        return new S3Address(new Uri(resolved.URL), bucket, region) {
            Client = Some(client),
            Prefix = prefix,
            Profile = profile,
        };
    }

    public static Operation<Uri> Presign(string key, HttpVerb verb, NodaTime.Duration expiry, Action<GetPreSignedUrlRequest> configure)
        => Operation.For<S3Interpreter, Uri>(Replay.Idempotent, (store, _) => store.Presign(key, verb, expiry, Some(configure)));

    public static Operation<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => Operation.For<S3Interpreter, Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            Replay.Idempotent,
            (store, _) => Execution.Direct(store.Objects.Uploads(prefix)));

    public static Operation<Unit> AbortUpload(string key, string uploadId)
        => Operation.For<S3Interpreter, Unit>(
            Replay.Idempotent,
            (store, _) => (store.Objects.ValidKey(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), StorageReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => Execution.Direct(store.Objects.Abort(valid, uploadId)))
                .As());

    public static Operation<WriteOutcome<FileReceipt>> ResumeUpload(string uploadId, BlobTarget.ContentAddressed target, BlobSource source, BlobHeaders headers)
        => Operation.For<S3Interpreter, WriteOutcome<FileReceipt>>(Replay.Once, (store, scope) =>
            (Fault.Unless(scope.IsNone && source is not BlobSource.Stored, StorageReason.Unsupported, (scope, source)),
                Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), StorageReason.Invalid, uploadId),
                S3Upload.Write(store.Objects, target, source, headers, None, Some(uploadId)))
            .Apply(static (_, _, write) => Execution.Direct(write, static result => result.Value))
            .As());

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) {
        return use(IO.lift(() => (
                ProtocolFor(Endpoint),
                Fault.Unless(!string.IsNullOrWhiteSpace(Bucket), StorageReason.Invalid, (Member: nameof(Bucket), Value: Bucket)),
                Fault.Unless(Client.IsSome || !string.IsNullOrWhiteSpace(Region), StorageReason.Invalid, (Member: nameof(Region), Value: Region)),
                NormalizePrefix(Prefix),
                ValidateTuning(),
                Fault.Unless(StageLeaseDuration.TotalSeconds >= 3 && StageLeaseDuration.TotalMilliseconds <= int.MaxValue,
                    StorageReason.Invalid, StageLeaseDuration))
            .Apply((protocol, _, _, normalizedPrefix, _, _) => {
                TransferUtilityConfig transfers = new();
                PartSizeBytes.Iter(size => transfers.MinSizeBeforePartUpload = size);
                ConcurrentServiceRequests.Iter(count => transfers.ConcurrentServiceRequests = count);
                return Client.Match(
                    Some: borrowed => new Bucket(this, protocol, transfers, borrowed, ownsClient: false, normalizedPrefix, now),
                    None: () => {
                        AmazonS3Config client = new() {
                            ForcePathStyle = true,
                            RequestChecksumCalculation = RequestChecksumCalculation.WHEN_REQUIRED,
                            ResponseChecksumValidation = ResponseChecksumValidation.WHEN_REQUIRED,
                        };
                        ConfigureClient.Iter(configure => configure(client));
                        client.ServiceURL = Endpoint.AbsoluteUri;
                        Optional(Region).Iter(region => client.AuthenticationRegion = region);
                        Credentials.Iter(credentials => client.DefaultAWSCredentials = credentials);
                        return new Bucket(this, protocol, transfers, new AmazonS3Client(client), ownsClient: true, normalizedPrefix, now);
                    });
            })
            .As()))
            .Map<StoreInterpreter>(bucket => new S3Interpreter(now, bucket, new S3StageBackend(bucket, now)))
            .BracketFail();

        static Fin<Protocol> ProtocolFor(Uri endpoint)
            => endpoint switch {
                { IsAbsoluteUri: true } when string.Equals(endpoint.Scheme, Uri.UriSchemeHttp, StringComparison.Ordinal) => Protocol.HTTP,
                { IsAbsoluteUri: true } when string.Equals(endpoint.Scheme, Uri.UriSchemeHttps, StringComparison.Ordinal) => Protocol.HTTPS,
                _ => Fault.Of(StorageReason.Invalid, (Member: nameof(Endpoint), Value: endpoint)),
            };
    }

    private Fin<Unit> ValidateTuning()
        => (Fault.Unless(PartSizeBytes.ForAll(size => size >= S3Upload.MinimumPartSize && size <= S3Upload.PartLimit(Profile)), StorageReason.Invalid, PartSizeBytes),
                Fault.Unless(ConcurrentServiceRequests.ForAll(static count => count > 0), StorageReason.Invalid, ConcurrentServiceRequests),
                Fault.Unless(WriterSpillBytes >= 0, StorageReason.Invalid, WriterSpillBytes))
            .Apply(static (_, _, _) => unit)
            .As();

    private static Fin<string> NormalizePrefix(Option<string> prefix)
        => prefix.Match<Fin<string>>(
            Some: static raw => {
                string trimmed = raw.TrimEnd('/');
                return !string.IsNullOrWhiteSpace(raw)
                    && string.Equals(raw, raw.Trim(), StringComparison.Ordinal)
                    && trimmed is [not '/', ..]
                    && Encoding.UTF8.GetByteCount(trimmed) < 1024
                    ? $"{trimmed}/"
                    : Fault.Of(StorageReason.Invalid, (Member: nameof(Prefix), Value: raw));
            },
            None: static () => "");
}
