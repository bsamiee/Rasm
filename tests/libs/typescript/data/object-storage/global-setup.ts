import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { provideScoped } from '@rasm/testing/provide-scoped';
import { Effect, Struct } from 'effect';
import { GenericContainer, Wait } from 'testcontainers';

// --- [VALUES] --------------------------------------------------------------------------

const PORT = 9000;
const CREDENTIALS = { accessKeyId: 'storage-access', secretAccessKey: 'storage-secret' };

// --- [COMPOSITION] ---------------------------------------------------------------------

const server = Effect.acquireDisposable(
    Effect.promise(() =>
        new GenericContainer(manifest.nx.metadata.docker.images.rustfs)
            .withEnvironment({ RUSTFS_ACCESS_KEY: CREDENTIALS.accessKeyId, RUSTFS_SECRET_KEY: CREDENTIALS.secretAccessKey, RUSTFS_CONSOLE_ENABLE: 'false' })
            .withTmpFs(Struct.Record(['/data', '/logs'], 'rw,uid=10001,gid=10001,mode=0700'))
            .withExposedPorts(PORT)
            .withWaitStrategy(Wait.forHttp('/health/ready', PORT))
            .start(),
    ),
).pipe(Effect.map((container) => ({ endpoint: `http://${container.getHost()}:${container.getFirstMappedPort()}`, region: 'us-east-1', credentials: CREDENTIALS })));

declare module 'vitest' {
    interface ProvidedContext {
        readonly rustfs: Effect.Success<typeof server>;
    }
}

const setup = provideScoped('rustfs', server);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
