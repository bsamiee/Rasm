import { CreateBucketCommand, S3Client } from '@aws-sdk/client-s3';
import { S3 } from '@rasm/object-storage/providers/s3';
import { containerImages } from '@rasm/testing/container-images';
import { ConfigProvider, Effect, Layer, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { GenericContainer, Wait } from 'testcontainers';

// --- [VALUES] --------------------------------------------------------------------------

const SETTINGS = { region: 'us-east-1', credentials: { accessKeyId: 'storage-access', secretAccessKey: 'storage-secret' }, forcePathStyle: true };
const PORT = 9000;

// --- [FIXTURES] ------------------------------------------------------------------------

const rustfs = Layer.unwrap(
    Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new GenericContainer(containerImages.rustfs)
                    .withEnvironment({ RUSTFS_ACCESS_KEY: SETTINGS.credentials.accessKeyId, RUSTFS_SECRET_KEY: SETTINGS.credentials.secretAccessKey, RUSTFS_CONSOLE_ENABLE: 'false' })
                    .withTmpFs(Struct.Record(['/data', '/logs'], 'rw,uid=10001,gid=10001,mode=0700'))
                    .withExposedPorts(PORT)
                    .withWaitStrategy(Wait.forHttp('/health/ready', PORT))
                    .start(),
            ),
        );
        const endpoint = `http://${container.getHost()}:${container.getFirstMappedPort()}`;
        const client = yield* Effect.acquireRelease(
            Effect.sync(() => new S3Client({ endpoint, ...SETTINGS })),
            (opened) => Effect.sync(() => opened.destroy()),
        );
        const bucket = 'objects';
        yield* Effect.promise(() => client.send(new CreateBucketCommand({ Bucket: bucket })));
        return S3.env(bucket).pipe(Layer.provideMerge(ConfigProvider.layer(ConfigProvider.fromUnknown({ AWS_ENDPOINT_URL_S3: endpoint, AWS_REGION: SETTINGS.region, AWS_ACCESS_KEY_ID: SETTINGS.credentials.accessKeyId, AWS_SECRET_ACCESS_KEY: SETTINGS.credentials.secretAccessKey }))), Layer.merge(FetchHttpClient.layer));
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { rustfs };
