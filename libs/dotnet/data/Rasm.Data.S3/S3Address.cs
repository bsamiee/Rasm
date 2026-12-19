using System.Text;
using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
using Rasm.Data.Files;

namespace Rasm.Data.S3;

// --- [TYPES] ---------------------------------------------------------------------------

public enum S3Conditions {
    Verified,
    Assumed,
}

public enum S3Profile {
    Standard,
    CloudflareR2,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record S3Address(Uri Endpoint, string Bucket, string Region, Option<AWSCredentials> Credentials = default) : StoreAddress {
    public Option<string> Prefix { get; init; }

    public Option<IAmazonS3> Client { get; init; }

    public S3Profile Profile { get; init; } = S3Profile.Standard;

    public bool ForcePathStyle { get; init; } = true;

    public RequestChecksumCalculation RequestChecksumCalculation { get; init; } = RequestChecksumCalculation.WHEN_REQUIRED;

    public ResponseChecksumValidation ResponseChecksumValidation { get; init; } = ResponseChecksumValidation.WHEN_REQUIRED;

    public S3Conditions Conditions { get; init; }

    public Option<long> PartSizeBytes { get; init; }

    public Option<int> ConcurrentServiceRequests { get; init; }

    public int WriterSpillBytes { get; init; } = 1 << 20;

    /// <summary>Use the SDK's multipart downloader for whole objects.</summary>
    public bool ParallelDownloads { get; init; }

    public Option<Action<AmazonS3Config>> ConfigureClient { get; init; }

    public TimeSpan StageLeaseDuration { get; init; } = TimeSpan.FromMinutes(1);

    public static S3Address Borrow(IAmazonS3 client, string bucket, Option<string> prefix = default) {
        string region = client.Config.AuthenticationRegion is { Length: > 0 } auth
            ? auth
            : client.Config.RegionEndpoint?.SystemName ?? "us-east-1";
        Uri endpoint = client.Config.ServiceURL is { Length: > 0 } url && Uri.TryCreate(url, UriKind.Absolute, out Uri? service)
            ? service
            : new Uri($"https://s3.{region}.amazonaws.com");
        return new S3Address(endpoint, bucket, region) {
            Client = Some(client),
            Prefix = prefix,
            ForcePathStyle = client.Config is AmazonS3Config s3 ? s3.ForcePathStyle : true,
            RequestChecksumCalculation = client.Config.RequestChecksumCalculation,
            ResponseChecksumValidation = client.Config.ResponseChecksumValidation,
        };
    }

    /// <summary>Consume an object stream while S3 holds the requested ETag precondition.</summary>
    public static Operation<Option<T>> Read<T>(string key, Revision revision, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default)
        => Operation.For<S3Interpreter, Option<T>>(Replay.Once, (store, scope) => store.Read(key, revision, read.IfNone(static () => new BlobRead.Full()), consume, scope));

    public static Operation<Uri> Presign(string key, HttpVerb verb, NodaTime.Duration expiry, Action<GetPreSignedUrlRequest> configure)
        => Operation.For<S3Interpreter, Uri>(Replay.Idempotent, (store, _) => store.Presign(key, verb, expiry, Some(configure)));

    /// <summary>Visit objects in listing order and return the number visited. Returning false stops pagination.</summary>
    public static Operation<long> Scan(Page page, Func<BlobMeta, IO<bool>> visit)
        => Operation.For<S3Interpreter, long>(Replay.Once, (store, _) => store.Scan(page, visit));

    public static Operation<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => Operation.For<S3Interpreter, Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            Replay.Idempotent,
            (store, _) => store.Objects.Uploads(prefix).Bind(uploads => IO.lift(uploads.Traverse(upload => Pending(store.Objects, upload)).As())).Map(IO.pure));

    public static Operation<Unit> AbortUpload(string key, string uploadId)
        => Operation.For<S3Interpreter, Unit>(
            Replay.Idempotent,
            (store, _) => (store.Objects.ValidKey(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), DataReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => store.Objects.Abort(valid, uploadId).Map(IO.pure))
                .As());

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => use(IO.lift(() => (
                (Endpoint.IsAbsoluteUri && Enum.TryParse(Endpoint.Scheme, ignoreCase: true, out Protocol scheme) ? Some(scheme) : None)
                    .ToFin(Fault.Of(DataReason.Invalid, (Member: nameof(Endpoint), Value: Endpoint))),
                Fault.Unless(!string.IsNullOrWhiteSpace(Bucket), DataReason.Invalid, (Member: nameof(Bucket), Value: Bucket)),
                Fault.Unless(!string.IsNullOrWhiteSpace(Region), DataReason.Invalid, (Member: nameof(Region), Value: Region)),
                NormalizePrefix(Prefix),
                ValidateTuning(),
                Fault.Unless(StageLeaseDuration.TotalSeconds >= 3 && StageLeaseDuration.TotalMilliseconds <= int.MaxValue,
                    DataReason.Invalid, StageLeaseDuration))
            .Apply((protocol, _, _, normalizedPrefix, _, _) => {
                TransferUtilityConfig transfers = new();
                PartSizeBytes.Iter(size => transfers.MinSizeBeforePartUpload = size);
                ConcurrentServiceRequests.Iter(count => transfers.ConcurrentServiceRequests = count);
                return Client.Match(
                    Some: borrowed => new Bucket(this, protocol, transfers, borrowed, ownsClient: false, normalizedPrefix, now),
                    None: () => {
                        AmazonS3Config client = new();
                        ConfigureClient.Iter(overrideConfig => overrideConfig(client));
                        client.ServiceURL = Endpoint.AbsoluteUri;
                        client.AuthenticationRegion = Region;
                        Credentials.Iter(credentials => client.DefaultAWSCredentials = credentials);
                        client.ForcePathStyle = ForcePathStyle;
                        client.RequestChecksumCalculation = RequestChecksumCalculation;
                        client.ResponseChecksumValidation = ResponseChecksumValidation;
                        return new Bucket(this, protocol, transfers, new AmazonS3Client(client), ownsClient: true, normalizedPrefix, now);
                    });
            })
            .As()))
            .Bind(bucket => bucket.Open().Map<StoreInterpreter>(_ => new S3Interpreter(now, bucket, new S3StageBackend(bucket, now))))
            .BracketFail();

    private Fin<Unit> ValidateTuning()
        => (Fault.Unless(PartSizeBytes.ForAll(static size => size is >= S3Upload.MinimumPartSize and <= S3Upload.MaximumPartSize), DataReason.Invalid, PartSizeBytes),
                Fault.Unless(ConcurrentServiceRequests.ForAll(static count => count > 0), DataReason.Invalid, ConcurrentServiceRequests),
                Fault.Unless(WriterSpillBytes >= 0, DataReason.Invalid, WriterSpillBytes))
            .Apply(static (_, _, _) => unit)
            .As();

    private static Fin<string> NormalizePrefix(Option<string> prefix)
        => prefix.Match<Fin<string>>(
            None: static () => "",
            Some: static raw => {
                string trimmed = raw.TrimEnd('/');
                return !string.IsNullOrWhiteSpace(raw)
                    && string.Equals(raw, raw.Trim(), StringComparison.Ordinal)
                    && !trimmed.StartsWith('/')
                    && trimmed.Length > 0
                    && Encoding.UTF8.GetByteCount(trimmed) < 1024
                    ? $"{trimmed}/"
                    : Fault.Of(DataReason.Invalid, (Member: nameof(Prefix), Value: raw));
            });

    private static Fin<(string Key, string UploadId, Instant InitiatedAt)> Pending(Bucket objects, MultipartUpload upload)
        => upload switch {
            { Key: { Length: > 0 } key, UploadId: { Length: > 0 } uploadId, Initiated: { } initiated } =>
                objects.PublicKey(key).Map(publicKey => (publicKey, uploadId, initiated.ToUniversalTime().ToInstant())),
            _ => Fault.Of(DataReason.Unreadable, (upload.Key, upload.UploadId)),
        };
}
