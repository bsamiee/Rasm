import { ByteSize, type Duration, Effect, Schema, String, Struct } from 'effect';
import { ObjectInfo } from '#/object-info';
import type { Provider } from '#/provider';

// --- [VALUES] --------------------------------------------------------------------------

const multipartLimits = { minimumPartSize: ByteSize.mebibytes(5), maximumParts: 10_000 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Sign = NonNullable<Provider['sign']>['run'];

const PartNumber = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: multipartLimits.maximumParts }));
const object = { key: Schema.String };
const upload = { ...object, uploadId: Schema.String };
const objectRequests = { GetObject: { ...object, filename: Schema.optional(Schema.String) }, PutObject: object, DeleteObject: object };
const multipart = { CreateMultipartUpload: object, UploadPart: { ...upload, partNumber: PartNumber }, ListParts: { ...upload, partNumberMarker: Schema.optional(PartNumber) }, CompleteMultipartUpload: upload, AbortMultipartUpload: upload };
const Request = Schema.TaggedUnion({ ...objectRequests, ...multipart });
const methods = { GetObject: 'GET', PutObject: 'PUT', CreateMultipartUpload: 'POST', DeleteObject: 'DELETE', UploadPart: 'PUT', ListParts: 'GET', CompleteMultipartUpload: 'POST', AbortMultipartUpload: 'DELETE' } as const satisfies Record<(typeof Request.Type)['_tag'], string>;

class PresignedUrl extends Schema.Opaque<PresignedUrl>()(Schema.Struct({ method: Schema.Literals([methods.GetObject, ...new Set(Object.values(methods).filter((method) => method !== methods.GetObject))]), url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {
    static readonly Upload = Schema.TaggedUnion({ PutObject: objectRequests.PutObject, ...multipart });
    static readonly Request = Request;
    static readonly multipartLimits = multipartLimits;

    static readonly methods = methods;

    static readonly cors = { methods: this.fields.method.literals, headers: [...Struct.keys(Struct.omit(ObjectInfo.Attributes.fields, ['metadata'])).map((name) => String.kebabCase(name)), 'if-none-match'], exposeHeaders: ['etag'] };

    static readonly signObjects = (maxExpiry: Duration.Duration, operations: (key: string, options: Parameters<Sign>[1]) => { readonly [K in keyof typeof objectRequests]: () => ReturnType<Sign> }): NonNullable<Provider['sign']> => ({
        maxExpiry,
        run: (target, options) => Request.matchOrElse(target, operations(target.key, options), () => Effect.fail({ _tag: 'Unsupported' as const })),
    });

    static readonly partSize = (size = 0, requested = multipartLimits.minimumPartSize) => Math.max(ByteSize.toNumberUnsafe(ByteSize.max(requested, multipartLimits.minimumPartSize)), Math.ceil(size / multipartLimits.maximumParts));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PresignedUrl };
