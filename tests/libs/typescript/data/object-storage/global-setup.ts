import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { provideScoped } from '@rasm/testing/provide-scoped';
import { Container } from '@rasm/testing/server/container';
import { Effect, Struct } from 'effect';
import { GenericContainer } from 'testcontainers';

// --- [VALUES] --------------------------------------------------------------------------

const CREDENTIALS = { accessKeyId: 'storage-access', secretAccessKey: 'storage-secret' };

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly rustfs: Effect.Success<typeof server>;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const server = Container.http(9000, '/health/ready', () =>
    new GenericContainer(manifest.nx.metadata.docker.images.rustfs).withEnvironment({ RUSTFS_ACCESS_KEY: CREDENTIALS.accessKeyId, RUSTFS_SECRET_KEY: CREDENTIALS.secretAccessKey, RUSTFS_CONSOLE_ENABLE: 'false' }).withTmpFs(Struct.Record(['/data', '/logs'], 'rw,uid=10001,gid=10001,mode=0700')),
).pipe(Effect.map(({ origin }) => ({ endpoint: origin, region: 'us-east-1', credentials: CREDENTIALS })));

const setup = provideScoped('rustfs', server);

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
