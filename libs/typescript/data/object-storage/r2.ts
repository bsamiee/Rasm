import { ByteSize, Effect, Option } from 'effect';
import { r2Store } from 'partial-content/r2';
import { ObjectStorage } from '#/storage';

// --- [COMPOSITION] ---------------------------------------------------------------------

const r2Storage = ({ bucket, name }: { readonly bucket: R2Bucket; readonly name: string }) =>
    ObjectStorage.layer(name, ({ run }) =>
        Effect.succeed({
            objects: r2Store({ bucket, reservedPrefix: '' }),
            stat: (key) => run(key, () => bucket.head(key)).pipe(Effect.map(Option.fromNullOr), Effect.map(Option.map(({ size, httpMetadata }) => ({ size: ByteSize.bytes(size), mime: httpMetadata?.contentType })))),
            abort: (key, uploadId) => run(key, () => bucket.resumeMultipartUpload(key, uploadId).abort()),
            delete: (key) => run(key, () => bucket.delete(key)),
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { r2Storage };
