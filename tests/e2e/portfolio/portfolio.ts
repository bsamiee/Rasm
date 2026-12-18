import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { type Page, test } from '@playwright/test';
import { Presigned } from '@rasm/object-storage/presigned';
import { startApp } from '@rasm/testing/web/start-app';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Effect, FileSystem, Function, Layer, Schema } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { CorePaths, Miniflare } from 'miniflare';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORWARDED = { id: 'x-forwarded-user', email: 'x-forwarded-email' } as const;
const OWNER = { [FORWARDED.id]: 'owner', [FORWARDED.email]: 'owner@portfolio.test' } as const;
const SAME_ORIGIN = { 'sec-fetch-site': 'same-origin' } as const;
const identities = { owner: OWNER, guest: { [FORWARDED.id]: 'guest', [FORWARDED.email]: 'guest@portfolio.test' }, sameOrigin: SAME_ORIGIN } as const;
const STORAGE = { binding: 'BUCKET', bucket: 'portfolio', accessKeyId: 'portfolio', secretAccessKey: 'portfolio' } as const;
const PIXEL = Uint8Array.fromBase64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
const SHEET = Uint8Array.fromBase64(
    'JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA4NDIgNTk1XSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgPj4KZW5kb2JqCjQgMCBvYmoKPDwgL1R5cGUgL0ZvbnQgL1N1YnR5cGUgL1R5cGUxIC9CYXNlRm9udCAvSGVsdmV0aWNhID4+CmVuZG9iago1IDAgb2JqCjw8IC9MZW5ndGggNDYgPj4Kc3RyZWFtCkJUIC9GMSA3MiBUZiA5NiAyNjAgVGQgKEhhcmJvdXIgc2VjdGlvbikgVGogRVQKZW5kc3RyZWFtCmVuZG9iagp4cmVmCjAgNgowMDAwMDAwMDAwIDY1NTM1IGYgCjAwMDAwMDAwMDkgMDAwMDAgbiAKMDAwMDAwMDA1OCAwMDAwMCBuIAowMDAwMDAwMTE1IDAwMDAwIG4gCjAwMDAwMDAyNDEgMDAwMDAgbiAKMDAwMDAwMDMxMSAwMDAwMCBuIAp0cmFpbGVyCjw8IC9TaXplIDYgL1Jvb3QgMSAwIFIgPj4Kc3RhcnR4cmVmCjQwNwolJUVPRgo=',
);
const section = { id: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'image', name: 'harbour-section.png', mime: 'image/png', size: PIXEL.length, width: 1600, height: 1000 } as const;
const room = { id: '5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e', kind: 'image', name: 'reading-room.png', mime: 'image/png', size: PIXEL.length, width: 1200, height: 1800 } as const;
const panorama = { id: '8a4f2c6e-1b3d-4e5f-a7c9-0d2e4f6a8b1c', kind: 'image', name: 'harbour-panorama.png', mime: 'image/png', size: PIXEL.length, width: 4000, height: 1000 } as const;
const drawings = { id: '1d3f5b7a-9c2e-4a6b-8d0f-2b4c6e8a0c1e', kind: 'pdf', name: 'drawing-set.pdf', mime: 'application/pdf', size: SHEET.length, pages: [{ width: 842, height: 595 }] } as const;
const content = {
    files: [
        { asset: section, bytes: PIXEL },
        { asset: room, bytes: PIXEL },
        { asset: panorama, bytes: PIXEL },
        { asset: drawings, bytes: SHEET },
    ],
    portfolio: {
        name: 'Studio Rasm',
        introduction: 'Housing, civic buildings, and studies of timber construction.',
        hero: { kind: 'image', assetId: room.id, role: 'photograph', alt: 'Reading room', framing: { mode: 'cover', x: 20, y: 80 } },
        entries: [
            {
                id: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f',
                kind: 'project',
                title: 'Harbour Library',
                compositions: [
                    ...(['left', 'center', 'right'] as const).flatMap((align, column) => (['full', 'medium', 'small'] as const).map((scale, row) => ({ id: `4c0d1e2f-5a6b-4c7d-8e9f-0000000000${column}${row}`, items: [{ kind: 'image', assetId: panorama.id, role: 'drawing' }], scale, align }))),
                    {
                        id: '4c0d1e2f-5a6b-4c7d-8e9f-000000000030',
                        items: [
                            { kind: 'image', assetId: section.id, role: 'drawing' },
                            { kind: 'image', assetId: room.id, role: 'photograph', framing: { mode: 'contain' } },
                        ],
                    },
                ],
            },
            { id: '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d', kind: 'study', title: 'Timber Joints' },
            { id: '3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04', kind: 'project', title: 'Quay Pavilion', compositions: [{ id: '4c0d1e2f-5a6b-4c7d-8e9f-000000000040', items: [{ kind: 'pdf', assetId: drawings.id, page: 1 }] }] },
            { id: '9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15', kind: 'project', title: 'Tide Archive', cover: { kind: 'image', assetId: section.id, role: 'drawing' } },
        ],
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Upload = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String })) });
const Cleared = Schema.Struct({ script: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const publish = Effect.fnUntraced(function* (origin: string, { files, portfolio }: { readonly files: readonly { readonly asset: { readonly id: string; readonly mime: string }; readonly bytes: Uint8Array }[]; readonly portfolio: object }) {
    const client = HttpClient.filterStatusOk(yield* HttpClient.HttpClient);
    const owner = HttpClient.mapRequest(client, Function.flow(HttpClientRequest.prependUrl(origin), HttpClientRequest.setHeaders({ ...OWNER, ...SAME_ORIGIN })));
    yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* ({ asset, bytes }) {
            const { attempt, objects } = yield* Effect.flatMap(owner.post('/api/assets', { body: HttpBody.jsonUnsafe(asset) }), HttpClientResponse.schemaBodyJson(Upload));
            const signed = yield* Effect.forEach(objects, ({ key }) => Effect.flatMap(owner.post('/api/assets/signatures', { body: HttpBody.jsonUnsafe({ method: 'PUT', key }) }), HttpClientResponse.schemaBodyJson(Presigned)));
            yield* Effect.forEach(signed, ({ url, headers }) => client.put(url, { headers, body: HttpBody.uint8Array(bytes, asset.mime) }), { discard: true });
            yield* owner.post(`/api/assets/${asset.id}/uploads/${attempt}`);
        }),
        { discard: true },
    );
    yield* owner.put('/api/published', { headers: { 'if-match': '"0"' }, body: HttpBody.jsonUnsafe(portfolio) });
});

const serve = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const state = yield* fs.makeTempDirectoryScoped({ prefix: 'portfolio-' });
    const emulated: ConstructorParameters<typeof Miniflare>[0] = {
        host: '127.0.0.1',
        port: 0,
        resourcePersistencePath: join(state, 'storage'),
        enableDevRegistry: false,
        telemetry: { enabled: false },
        workers: [
            {
                config: {
                    name: STORAGE.bucket,
                    compatibilityDate: '2026-10-01',
                    manifest: { mainModule: 'index.js', modules: { 'index.js': { type: 'esm', contents: 'export default { fetch: () => new Response(null, { status: 404 }) }' } } },
                    env: { [STORAGE.binding]: { type: 'r2', name: STORAGE.bucket, dev: { experimentalS3Credentials: { accessKeyId: STORAGE.accessKeyId, secretAccessKey: STORAGE.secretAccessKey } } } },
                },
                dev: {},
            },
        ],
    };
    const storage = yield* Effect.acquireRelease(
        Effect.sync(() => new Miniflare(emulated)),
        (held) => Effect.promise(() => held.dispose()),
    );
    const [stored, identityEnv] = yield* Effect.all([Effect.promise(() => storage.ready), Identity.encodeEnv({ _tag: 'ForwardAuth', ...FORWARDED, logout: '/' }, [OWNER[FORWARDED.email]])]);
    const database = join(state, 'portfolio.sqlite');
    const { origin } = yield* startApp({
        product: '@rasm/portfolio',
        entry: join(App.bundle.environment, `${App.bundle.entry}.js`),
        readiness: App.probes.readiness,
        env: { DB: database, BUCKET: STORAGE.bucket, AWS_ENDPOINT_URL_S3: new URL(CorePaths.R2_S3, stored).href, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: STORAGE.accessKeyId, AWS_SECRET_ACCESS_KEY: STORAGE.secretAccessKey, ...identityEnv },
    });
    const reset = Effect.gen(function* () {
        const held = yield* Effect.acquireDisposable(Effect.sync(() => new DatabaseSync(database, { timeout: 5000 })));
        const { script } = yield* Schema.decodeUnknownEffect(Cleared)(held.prepare(`SELECT group_concat(format('DELETE FROM "%w"', name), ';') AS script FROM sqlite_schema WHERE type = 'table' AND name NOT GLOB 'sqlite_*'`).get());
        held.exec(`BEGIN;${script};COMMIT`);
        const bucket = yield* Effect.promise(() => storage.getR2Bucket(STORAGE.binding));
        const { objects } = yield* Effect.promise(() => bucket.list());
        const keys = objects.map(({ key }) => key);
        yield* Effect.promise(() => bucket.delete(keys));
    }).pipe(Effect.scoped);
    return { origin, reset };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const portfolio = test.extend<{ readonly owner: Page }, { readonly site: { readonly origin: string; readonly publish: (shown: Parameters<typeof publish>[1]) => Promise<void>; readonly reset: () => Promise<void>; readonly content: typeof content; readonly headers: typeof identities } }>({
    site: [
        ({}, use) =>
            Effect.provide(serve, Layer.merge(layerNodeHttp, layer)).pipe(
                Effect.flatMap(({ origin, reset }) => Effect.promise(() => use({ origin, publish: (shown) => publish(origin, shown).pipe(Effect.provide(layerNodeHttp), Effect.runPromise), reset: () => Effect.runPromise(reset), content, headers: identities }))),
                Effect.scoped,
                Effect.runPromise,
            ),
        { scope: 'worker' },
    ],
    baseURL: ({ site: { origin } }, use) => use(origin),
    owner: ({ browser, baseURL }, use) =>
        Effect.acquireDisposable(Effect.promise(() => browser.newContext({ extraHTTPHeaders: OWNER, ...(baseURL !== undefined && { baseURL }) }))).pipe(
            Effect.flatMap((context) => Effect.promise(() => context.newPage().then(use))),
            Effect.scoped,
            Effect.runPromise,
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { portfolio };
