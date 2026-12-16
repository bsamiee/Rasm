using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;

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

    public static Operation<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => Operation.For<S3Interpreter, Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            idempotent: true,
            (store, _) => S3Interpreter.Staged(store.Objects.Uploads(prefix).Bind(static uploads => IO.lift(uploads.Traverse(Pending).As()))));

    public static Operation<Unit> AbortUpload(string key, string uploadId)
        => Operation.For<S3Interpreter, Unit>(
            idempotent: true,
            (store, _) => (S3Interpreter.Key(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), DataReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => S3Interpreter.Staged(store.Objects.Abort(valid, uploadId)))
                .As());

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => (
                ((Endpoint.IsAbsoluteUri ? Endpoint.Scheme : null) switch {
                    Uri.UriSchemeHttp => Some(Protocol.HTTP),
                    Uri.UriSchemeHttps => Some(Protocol.HTTPS),
                    _ => None,
                }).ToFin(Fault.Of(DataReason.Invalid, (Member: nameof(Endpoint), Value: Endpoint))),
                Fault.Unless(!string.IsNullOrWhiteSpace(Bucket), DataReason.Invalid, (Member: nameof(Bucket), Value: Bucket)),
                Fault.Unless(!string.IsNullOrWhiteSpace(Region), DataReason.Invalid, (Member: nameof(Region), Value: Region)),
                Fault.Unless(PartSizeBytes.ForAll(static size => size is >= S3Upload.MinimumPartSize and <= S3Upload.MaximumPartSize), DataReason.Invalid, PartSizeBytes),
                Fault.Unless(ConcurrentServiceRequests.ForAll(static count => count > 0), DataReason.Invalid, ConcurrentServiceRequests))
            .Apply(StoreInterpreter (protocol, _, _, _, _) => {
                TransferUtilityConfig transfers = new();
                PartSizeBytes.Iter(size => transfers.MinSizeBeforePartUpload = size);
                ConcurrentServiceRequests.Iter(count => transfers.ConcurrentServiceRequests = count);
                return new S3Interpreter(now, new Bucket(this, protocol, transfers, new AmazonS3Client(new AmazonS3Config {
                    ServiceURL = Endpoint.AbsoluteUri,
                    AuthenticationRegion = Region,
                    DefaultAWSCredentials = Credentials.ValueUnsafe(),
                    ForcePathStyle = ForcePathStyle,
                    RequestChecksumCalculation = RequestChecksumCalculation,
                    ResponseChecksumValidation = ResponseChecksumValidation,
                })));
            })
            .As());

    private static Fin<(string Key, string UploadId, Instant InitiatedAt)> Pending(MultipartUpload upload)
        => upload switch {
            { Key: { Length: > 0 } key, UploadId: { Length: > 0 } uploadId, Initiated: { } initiated } => (key, uploadId, initiated.ToUniversalTime().ToInstant()),
            _ => Fault.Of(DataReason.Unreadable, (upload.Key, upload.UploadId)),
        };
}
