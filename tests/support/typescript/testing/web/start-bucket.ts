import { join } from 'node:path';
import { Effect, type Scope } from 'effect';
import { CorePaths, Miniflare } from 'miniflare';

// --- [VALUES] --------------------------------------------------------------------------

const credentials = { accessKeyId: 'bucket', secretAccessKey: 'bucket' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const startBucket: (options: { readonly name: string; readonly state: string }) => Effect.Effect<{ readonly env: Readonly<Record<string, string>>; readonly bucket: Awaited<ReturnType<Miniflare['getR2Bucket']>> }, never, Scope.Scope> = Effect.fnUntraced(function* ({ name, state }) {
    const emulated: ConstructorParameters<typeof Miniflare>[0] = {
        host: '127.0.0.1',
        port: 0,
        resourcePersistencePath: join(state, 'bucket'),
        enableDevRegistry: false,
        telemetry: { enabled: false },
        workers: [
            {
                config: { name, compatibilityDate: '2026-11-27', manifest: { mainModule: 'index.js', modules: { 'index.js': { type: 'esm', contents: 'export default { fetch: () => new Response(null, { status: 404 }) }' } } }, env: { BUCKET: { type: 'r2', name, dev: { experimentalS3Credentials: credentials } } } },
                dev: {},
            },
        ],
    };
    const storage = yield* Effect.acquireRelease(
        Effect.sync(() => new Miniflare(emulated)),
        (held) => Effect.promise(() => held.dispose()),
    );
    const address = yield* Effect.promise(() => storage.ready);
    return { env: { AWS_ENDPOINT_URL_S3: new URL(CorePaths.R2_S3, address).href, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: credentials.accessKeyId, AWS_SECRET_ACCESS_KEY: credentials.secretAccessKey }, bucket: yield* Effect.promise(() => storage.getR2Bucket('BUCKET')) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { startBucket };
