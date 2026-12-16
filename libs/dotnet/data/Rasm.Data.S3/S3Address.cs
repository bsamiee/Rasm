using Amazon.Runtime;
using Amazon.S3;
using Amazon.S3.Model;
using Amazon.S3.Transfer;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [TYPES] ---------------------------------------------------------------------------

public enum S3Addressing {
    PathStyle,
    VirtualHosted,
}

public enum S3Conditions {
    Enforced,
    Checked,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record S3Address(Uri Endpoint, string Bucket, string Region, Option<AWSCredentials> Credentials = default, Option<long> PartSizeBytes = default,
    S3Addressing Addressing = S3Addressing.PathStyle, RequestChecksumCalculation Checksum = RequestChecksumCalculation.WHEN_REQUIRED,
    S3Conditions Conditions = S3Conditions.Enforced) : StoreAddress {
    internal (ResponseChecksumValidation Validation, ChecksumAlgorithm? Algorithm, ChecksumType? Type) Integrity
        => Checksum switch {
            RequestChecksumCalculation.WHEN_REQUIRED => (ResponseChecksumValidation.WHEN_REQUIRED, null, null),
            RequestChecksumCalculation.WHEN_SUPPORTED => (ResponseChecksumValidation.WHEN_SUPPORTED, ChecksumAlgorithm.CRC64NVME, ChecksumType.FULL_OBJECT),
        };

    public static Op<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => new EngineOp<S3Interpreter, Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            Idempotent: true,
            (store, _) => S3Interpreter.Plan(Fin.Succ(store.Uploads(prefix).Bind(static uploads => IO.lift(uploads.MapM(
                Fin<(string Key, string UploadId, Instant InitiatedAt)> (MultipartUpload upload) => upload switch {
                    { Key: { } key, UploadId: { } uploadId, Initiated: { } initiated } => (key, uploadId, initiated.ToUniversalTime().ToInstant()),
                    _ => Fault.Of(DataReason.Unreadable, (upload.Key, upload.UploadId)),
                }))))));

    public static Op<Unit> AbortUpload(string key, string uploadId)
        => new EngineOp<S3Interpreter, Unit>(
            Idempotent: true,
            (store, _) => S3Interpreter.Plan((S3Interpreter.Key(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), DataReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => store.Abort(valid, uploadId))
                .As()));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => (
                (Endpoint.IsAbsoluteUri ? HashMap((Uri.UriSchemeHttp, Protocol.HTTP), (Uri.UriSchemeHttps, Protocol.HTTPS)).Find(Endpoint.Scheme) : None)
                    .ToFin(Fault.Of(DataReason.Invalid, (Member: nameof(Endpoint), Value: Endpoint))),
                Fault.Unless(!string.IsNullOrWhiteSpace(Bucket), DataReason.Invalid, (Member: nameof(Bucket), Value: Bucket)),
                Fault.Unless(!string.IsNullOrWhiteSpace(Region), DataReason.Invalid, (Member: nameof(Region), Value: Region)),
                PartSizeBytes
                    .Traverse(static size => Fault.Unless(size is >= 5L << 20 and <= 5L << 30, DataReason.Invalid, (Member: nameof(PartSizeBytes), Value: size)).Map(_ => size))
                    .As())
            .Apply(StoreInterpreter (protocol, _, _, size) => new S3Interpreter(
                now,
                this,
                protocol,
                new AmazonS3Client(new AmazonS3Config {
                    ServiceURL = Endpoint.AbsoluteUri,
                    AuthenticationRegion = Region,
                    DefaultAWSCredentials = Credentials.ValueUnsafe(),
                    ForcePathStyle = Addressing is S3Addressing.PathStyle,
                    RequestChecksumCalculation = Checksum,
                    ResponseChecksumValidation = Integrity.Validation,
                }),
                new TransferUtilityConfig { MinSizeBeforePartUpload = size.IfNone(static () => new TransferUtilityConfig().MinSizeBeforePartUpload) }))
            .As());
}
