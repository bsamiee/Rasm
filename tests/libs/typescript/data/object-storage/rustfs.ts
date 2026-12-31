import { CreateBucketCommand, S3Client } from '@aws-sdk/client-s3';
import { S3 } from '@rasm/object-storage/providers/s3';
import { SignatureV4 } from '@rasm/object-storage/signature-v4';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { uploadObject } from '@rasm/object-storage/upload-object';
import { Config, ConfigProvider, Context, Effect, Layer, Schedule, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { inject } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

class Rustfs extends Context.Service<Rustfs, { readonly client: S3Client; readonly bucket: string }>()('@rasm/test-object-storage/rustfs') {
    static readonly settings = Config.all({ bucket: Config.NonEmptyString('BUCKET'), ...SignatureV4.environment });

    static readonly layer = Layer.unwrap(
        Effect.gen(function* () {
            const { endpoint, region, credentials } = inject('rustfs');
            const bucket = SecureRandom.uuidV7Unsafe();
            const client = yield* Effect.acquireRelease(
                Effect.sync(() => new S3Client({ endpoint, region, credentials, forcePathStyle: true })),
                (opened) => Effect.sync(() => opened.destroy()),
            );
            yield* Effect.promise(() => client.send(new CreateBucketCommand({ Bucket: bucket })));
            return S3.layerConfig(Rustfs.settings).pipe(
                Layer.provideMerge(ConfigProvider.layer(ConfigProvider.fromUnknown({ BUCKET: bucket, AWS_ENDPOINT_URL_S3: endpoint, AWS_REGION: region, AWS_ACCESS_KEY_ID: credentials.accessKeyId, AWS_SECRET_ACCESS_KEY: credentials.secretAccessKey }))),
                Layer.merge(FetchHttpClient.layer),
                Layer.merge(Layer.succeed(Rustfs, { bucket, client })),
            );
        }),
    );

    static readonly interruptUpload = Effect.fnUntraced(function* (options: Omit<Parameters<typeof uploadObject>[0], 'sign'>) {
        const { sign } = yield* ObjectStorage;
        const failure = yield* uploadObject({
            retry: Schedule.recurs(0),
            ...options,
            sign: (request) =>
                Effect.filterOrFail(
                    sign(request),
                    () => request._tag !== 'CompleteMultipartUpload',
                    () => request,
                ),
        }).pipe(Stream.runDrain, Effect.flip);
        return yield* failure._tag === 'CompleteMultipartUpload' ? Effect.succeed(failure.uploadId) : Effect.fail(failure);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rustfs };
