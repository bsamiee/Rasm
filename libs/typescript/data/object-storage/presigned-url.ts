import { ByteSize, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const multipartLimits = { minimumPartSize: ByteSize.mebibytes(5), maximumParts: 10_000 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const PartNumber = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: multipartLimits.maximumParts }));
const uploads = {
    PutObject: { key: Schema.String },
    CreateMultipartUpload: { key: Schema.String },
    UploadPart: { key: Schema.String, uploadId: Schema.String, partNumber: PartNumber },
    ListParts: { key: Schema.String, uploadId: Schema.String, partNumberMarker: Schema.optional(PartNumber) },
    CompleteMultipartUpload: { key: Schema.String, uploadId: Schema.String },
    AbortMultipartUpload: { key: Schema.String, uploadId: Schema.String },
};
const Request = Schema.TaggedUnion({ ...uploads, GetObject: { key: Schema.String }, DeleteObject: { key: Schema.String } });

class PresignedUrl extends Schema.Opaque<PresignedUrl>()(Schema.Struct({ method: Schema.Literals(['GET', 'PUT', 'POST', 'DELETE']), url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {
    static readonly Upload = Schema.TaggedUnion(uploads);
    static readonly Request = Request;

    static readonly methods = { GetObject: 'GET', PutObject: 'PUT', DeleteObject: 'DELETE', CreateMultipartUpload: 'POST', UploadPart: 'PUT', ListParts: 'GET', CompleteMultipartUpload: 'POST', AbortMultipartUpload: 'DELETE' } as const satisfies Record<(typeof Request)['Type']['_tag'], PresignedUrl['method']>;

    static readonly partSize = (size = 0, requested = multipartLimits.minimumPartSize) => Math.max(ByteSize.toNumberUnsafe(ByteSize.max(requested, multipartLimits.minimumPartSize)), Math.ceil(size / multipartLimits.maximumParts));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PresignedUrl };
