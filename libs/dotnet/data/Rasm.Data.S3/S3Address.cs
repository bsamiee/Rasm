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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record S3Address(Uri Endpoint, string Bucket, string Region, Option<AWSCredentials> Credentials = default, Option<long> PartSizeBytes = default,
    S3Addressing Addressing = S3Addressing.PathStyle, RequestChecksumCalculation Checksum = RequestChecksumCalculation.WHEN_REQUIRED) : StoreAddress {
    internal (ResponseChecksumValidation Validation, ChecksumAlgorithm? Algorithm, ChecksumType? Type) Integrity
        => Checksum switch {
            RequestChecksumCalculation.WHEN_REQUIRED => (ResponseChecksumValidation.WHEN_REQUIRED, null, null),
            RequestChecksumCalculation.WHEN_SUPPORTED => (ResponseChecksumValidation.WHEN_SUPPORTED, ChecksumAlgorithm.CRC64NVME, ChecksumType.FULL_OBJECT),
        };

    public static Op<Seq<(string Key, string UploadId, Instant InitiatedAt)>> PendingUploads(Option<string> prefix = default)
        => new S3Operation<Seq<(string Key, string UploadId, Instant InitiatedAt)>>(
            (Operation: nameof(PendingUploads), Prefix: prefix),
            store => store.Uploads(prefix).Bind(static uploads => IO.lift(uploads.MapM(
                Fin<(string Key, string UploadId, Instant InitiatedAt)> (MultipartUpload upload) => upload switch {
                    { Key: { } key, UploadId: { } uploadId, Initiated: { } initiated } => (key, uploadId, initiated.ToUniversalTime().ToInstant()),
                    _ => Fault.Of(DataReason.Unreadable, (upload.Key, upload.UploadId)),
                }))));

    public static Op<Unit> AbortUpload(string key, string uploadId)
        => new S3Operation<Unit>(
            (Operation: nameof(AbortUpload), Key: key, UploadId: uploadId),
            store => (S3Interpreter.Key(key), Fault.Unless(!string.IsNullOrWhiteSpace(uploadId), DataReason.Invalid, (Key: key, UploadId: uploadId)))
                .Apply((valid, _) => store.Abort(valid, uploadId))
                .As());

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

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record S3Operation<T>(object Subject, Func<S3Interpreter, Fin<IO<T>>> Planner) : Op<T> {
    protected override bool IsIdempotent => true;

    protected override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => target is S3Interpreter store ? S3Interpreter.Plan(Planner(store)) : Fault.Of(DataReason.Unsupported, Subject);
}
