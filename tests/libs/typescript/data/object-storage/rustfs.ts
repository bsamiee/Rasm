import { CreateBucketCommand, S3Client } from '@aws-sdk/client-s3';
import { S3 } from '@rasm/object-storage/providers/s3';
import { SignatureV4 } from '@rasm/object-storage/signature-v4';
import { Config, ConfigProvider, Effect, Layer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { inject } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const rustfs = Layer.unwrap(
    Effect.gen(function* () {
        const { endpoint, region, credentials } = inject('rustfs');
        const bucket = SecureRandom.uuidV7Unsafe();
        const client = yield* Effect.acquireRelease(
            Effect.sync(() => new S3Client({ endpoint, region, credentials, forcePathStyle: true })),
            (opened) => Effect.sync(() => opened.destroy()),
        );
        yield* Effect.promise(() => client.send(new CreateBucketCommand({ Bucket: bucket })));
        return S3.layerConfig(Config.all({ bucket: Config.NonEmptyString('BUCKET'), ...SignatureV4.environment })).pipe(
            Layer.provideMerge(ConfigProvider.layer(ConfigProvider.fromUnknown({ BUCKET: bucket, AWS_ENDPOINT_URL_S3: endpoint, AWS_REGION: region, AWS_ACCESS_KEY_ID: credentials.accessKeyId, AWS_SECRET_ACCESS_KEY: credentials.secretAccessKey }))),
            Layer.merge(FetchHttpClient.layer),
        );
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { rustfs };
