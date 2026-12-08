import { ByteSize, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const multipart = { partSize: ByteSize.mebibytes(5), parts: 10_000 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PartNumber = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: multipart.parts }));
const UploadRequest = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('UploadPart'), method: Schema.tag('PUT'), key: Schema.String, uploadId: Schema.String, partNumber: PartNumber }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('PutObject'), method: Schema.tag('PUT'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CompleteMultipartUpload'), method: Schema.tag('POST'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CreateMultipartUpload'), method: Schema.tag('POST'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('ListParts'), method: Schema.tag('GET'), key: Schema.String, uploadId: Schema.String, partNumberMarker: Schema.optional(PartNumber) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('AbortMultipartUpload'), method: Schema.tag('DELETE'), key: Schema.String, uploadId: Schema.String }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Request = Schema.Union([...UploadRequest.members, Schema.Struct({ _tag: Schema.tagDefaultOmit('GetObject'), method: Schema.tag('GET'), key: Schema.String })]).pipe(Schema.toTaggedUnion('_tag'));

class Presigned extends Schema.Opaque<Presigned>()(Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {
    static readonly multipart = multipart;
    static readonly UploadRequest = UploadRequest;
    static readonly Request = Request;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Presigned };
