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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record S3Address(Uri Endpoint, string Bucket, string Region, Option<AWSCredentials> Credentials = default) : StoreAddress {
    public bool ForcePathStyle { get; init; } = true;

    public RequestChecksumCalculation RequestChecksumCalculation { get; init; } = RequestChecksumCalculation.WHEN_REQUIRED;

    public ResponseChecksumValidation ResponseChecksumValidation { get; init; } = ResponseChecksumValidation.WHEN_REQUIRED;

    public S3Conditions Conditions { get; init; }

    public Option<long> PartSizeBytes { get; init; }

    public Option<int> ConcurrentServiceRequests { get; init; }

    /// <summary>Use the SDK's multipart downloader for whole objects.</summary>
    public bool ParallelDownloads { get; init; }

    public Option<Action<AmazonS3Config>> ConfigureClient { get; init; }

    public TimeSpan StageLeaseDuration { get; init; } = TimeSpan.FromMinutes(1);

    /// <summary>Consume an object stream while S3 holds the requested ETag precondition.</summary>
    public static Operation<Option<T>> Read<T>(string key, Revision revision, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default)
        => Operation.For<S3Interpreter, Option<T>>(Replay.Once, (store, _) => store.Read(key, revision, read.IfNone(static () => new BlobRead.Full()), consume));

    public static Operation<Uri> Presign(string key, HttpVerb verb, NodaTime.Duration expiry, Action<GetPreSignedUrlRequest> configure)
        => Operation.For<S3Interpreter, Uri>(Replay.Idempotent, (store, _) => store.Presign(key, verb, expiry, Some(configure)));

    /// <summary>Visit objects in listing order and return the number visited. Returning false stops pagination.</summary>
    public static Operation<long> Scan(Page page, Func<BlobMeta, IO<bool>> visit)
        => Operation.For<S3Interpreter, long>(Replay.Once, (store, _) => store.Scan(page, visit));

    public static Operation<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => Operation.For<S3Interpreter, Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            Replay.Idempotent,
            (store, _) => store.Objects.Uploads(prefix).Bind(static uploads => IO.lift(uploads.Traverse(Pending).As())).Map(IO.pure));

    public static Operation<Unit> AbortUpload(string key, string uploadId)
        => Operation.For<S3Interpreter, Unit>(
            Replay.Idempotent,
            (store, _) => (S3Interpreter.Key(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), DataReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => store.Objects.Abort(valid, uploadId).Map(IO.pure))
                .As());

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => use(IO.lift(() => (
                (Endpoint.IsAbsoluteUri && Enum.TryParse(Endpoint.Scheme, ignoreCase: true, out Protocol scheme) ? Some(scheme) : None)
                    .ToFin(Fault.Of(DataReason.Invalid, (Member: nameof(Endpoint), Value: Endpoint))),
                Fault.Unless(!string.IsNullOrWhiteSpace(Bucket), DataReason.Invalid, (Member: nameof(Bucket), Value: Bucket)),
                Fault.Unless(!string.IsNullOrWhiteSpace(Region), DataReason.Invalid, (Member: nameof(Region), Value: Region)),
                Fault.Unless(PartSizeBytes.ForAll(static size => size is >= S3Upload.MinimumPartSize and <= S3Upload.MaximumPartSize), DataReason.Invalid, PartSizeBytes),
                Fault.Unless(ConcurrentServiceRequests.ForAll(static count => count > 0), DataReason.Invalid, ConcurrentServiceRequests),
                Fault.Unless(StageLeaseDuration.TotalSeconds >= 3 && StageLeaseDuration.TotalMilliseconds <= int.MaxValue,
                    DataReason.Invalid, StageLeaseDuration))
            .Apply((protocol, _, _, _, _, _) => {
                TransferUtilityConfig transfers = new();
                PartSizeBytes.Iter(size => transfers.MinSizeBeforePartUpload = size);
                ConcurrentServiceRequests.Iter(count => transfers.ConcurrentServiceRequests = count);
                AmazonS3Config client = new();
                ConfigureClient.Iter(overrideConfig => overrideConfig(client));
                client.ServiceURL = Endpoint.AbsoluteUri;
                client.AuthenticationRegion = Region;
                Credentials.Iter(credentials => client.DefaultAWSCredentials = credentials);
                client.ForcePathStyle = ForcePathStyle;
                client.RequestChecksumCalculation = RequestChecksumCalculation;
                client.ResponseChecksumValidation = ResponseChecksumValidation;
                return new Bucket(this, protocol, transfers, new AmazonS3Client(client));
            })
            .As()))
            .Bind(bucket => bucket.Open().Map<StoreInterpreter>(_ => new S3Interpreter(now, bucket, new S3StageBackend(bucket))))
            .BracketFail();

    private static Fin<(string Key, string UploadId, Instant InitiatedAt)> Pending(MultipartUpload upload)
        => upload switch {
            { Key: { Length: > 0 } key, UploadId: { Length: > 0 } uploadId, Initiated: { } initiated } => (key, uploadId, initiated.ToUniversalTime().ToInstant()),
            _ => Fault.Of(DataReason.Unreadable, (upload.Key, upload.UploadId)),
        };
}
