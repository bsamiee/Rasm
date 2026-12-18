import { CreateBucketCommand, S3Client } from '@aws-sdk/client-s3';
import { S3 } from '@rasm/object-storage/providers/s3';
import { containerImages } from '@rasm/testing/container-images';
import { ConfigProvider, Effect, Layer, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { GenericContainer, Wait } from 'testcontainers';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CREDENTIALS = { accessKeyId: 'storage-access', secretAccessKey: 'storage-secret' };
const BUCKET = 'objects';
const REGION = 'us-east-1';
const PORT = 9000;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rustfs = Layer.unwrap(
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new GenericContainer(containerImages.rustfs)
                    .withEnvironment({ RUSTFS_ACCESS_KEY: CREDENTIALS.accessKeyId, RUSTFS_SECRET_KEY: CREDENTIALS.secretAccessKey, RUSTFS_CONSOLE_ENABLE: 'false' })
                    .withTmpFs(Struct.Record(['/data', '/logs'], 'rw,uid=10001,gid=10001,mode=0700'))
                    .withExposedPorts(PORT)
                    .withWaitStrategy(Wait.forHttp('/health/ready', PORT))
                    .start(),
            ),
        );
        const endpoint = `http://${container.getHost()}:${container.getMappedPort(PORT)}`;
        const client = yield* Effect.acquireRelease(
            Effect.sync(() => new S3Client({ endpoint, region: REGION, credentials: CREDENTIALS, forcePathStyle: true })),
            (opened) => Effect.sync(() => opened.destroy()),
        );
        yield* Effect.promise(() => client.send(new CreateBucketCommand({ Bucket: BUCKET })));
        return S3.env(BUCKET).pipe(Layer.provideMerge(ConfigProvider.layer(ConfigProvider.fromUnknown({ AWS_ENDPOINT_URL_S3: endpoint, AWS_REGION: REGION, AWS_ACCESS_KEY_ID: CREDENTIALS.accessKeyId, AWS_SECRET_ACCESS_KEY: CREDENTIALS.secretAccessKey }))), Layer.merge(FetchHttpClient.layer));
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { rustfs };
