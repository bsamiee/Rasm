import { AbortMultipartUploadCommand, DeleteObjectCommand, HeadObjectCommand, NoSuchUpload, NotFound, S3Client, S3ServiceException } from '@aws-sdk/client-s3';
import { ByteSize, Effect, Function, Option, Redacted } from 'effect';
import { s3Store } from 'partial-content/s3';
import { ObjectStorage } from '#/storage';

// --- [COMPOSITION] ---------------------------------------------------------------------

const s3Storage = (bucket: string) =>
    ObjectStorage.layer(
        bucket,
        Effect.fnUntraced(function* ({ endpoint, region, accessKeyId, secretAccessKey, run }) {
            const client = yield* Effect.acquireRelease(
                Effect.sync(() => new S3Client({ forcePathStyle: true, requestChecksumCalculation: 'WHEN_REQUIRED', endpoint, region, credentials: { accessKeyId: Redacted.value(accessKeyId), secretAccessKey: Redacted.value(secretAccessKey) } })),
                (opened) => Effect.sync(() => opened.destroy()),
            );
            return {
                objects: s3Store({ client, bucket, reservedPrefix: '' }),
                stat: (key) =>
                    run(key, (abortSignal) => client.send(new HeadObjectCommand({ Bucket: bucket, Key: key }), { abortSignal })).pipe(
                        Effect.map(({ ContentLength = 0, ContentType }) => Option.some({ size: ByteSize.bytes(ContentLength), mime: ContentType })),
                        Effect.catchIf(({ cause }) => cause instanceof NotFound || (cause instanceof S3ServiceException && cause.$metadata.httpStatusCode === 404), Function.constant(Effect.succeedNone)),
                    ),
                abort: (key, UploadId) => run(key, (abortSignal) => client.send(new AbortMultipartUploadCommand({ Bucket: bucket, Key: key, UploadId }), { abortSignal })).pipe(Effect.catchIf(({ cause }) => cause instanceof NotFound || cause instanceof NoSuchUpload, Function.constant(Effect.void))),
                delete: (key) => run(key, (abortSignal) => client.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }), { abortSignal })),
            };
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { s3Storage };
