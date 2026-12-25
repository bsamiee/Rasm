import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import type { Page } from '@playwright/test';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { builtApp } from '@rasm/testing/built-app';
import { appTest } from '@rasm/testing/playwright/app-test';
import { startApp } from '@rasm/testing/web/start-app';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Effect, FileSystem, Layer, Schema } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { CorePaths, Miniflare } from 'miniflare';

// --- [VALUES] --------------------------------------------------------------------------

const FORWARDED = { id: 'x-forwarded-user', email: 'x-forwarded-email' } as const;
const identities = { owner: { [FORWARDED.id]: 'owner', [FORWARDED.email]: 'owner@portfolio.test' }, signedIn: { [FORWARDED.id]: 'signed-in', [FORWARDED.email]: 'signed-in@portfolio.test' }, sameOrigin: { 'sec-fetch-site': 'same-origin' } } as const;
const STORAGE = { binding: 'BUCKET', bucket: 'portfolio', accessKeyId: 'portfolio', secretAccessKey: 'portfolio' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Upload = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeScripts = Schema.decodeUnknownEffect(Schema.Struct({ clear: Schema.String, fill: Schema.String }));

const publish = Effect.fnUntraced(function* (client: HttpClient.HttpClient, { files, portfolio }: typeof content) {
    const owner = client.pipe(HttpClient.mapRequest(HttpClientRequest.setHeaders({ ...identities.owner, ...identities.sameOrigin })), HttpClient.filterStatusOk);
    const storage = HttpClient.filterStatusOk(yield* HttpClient.HttpClient);
    yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* ({ asset, bytes }) {
            const { attempt, objects } = yield* Effect.flatMap(owner.post('/api/assets', { body: HttpBody.jsonUnsafe(asset) }), HttpClientResponse.schemaBodyJson(Upload));
            const signed = yield* Effect.forEach(objects, ({ key }) => Effect.flatMap(owner.post('/api/assets/signatures', { body: HttpBody.jsonUnsafe(PresignedUrl.Upload.cases.PutObject.make({ key })) }), HttpClientResponse.schemaBodyJson(PresignedUrl)));
            yield* Effect.forEach(signed, ({ url, headers }) => storage.put(url, { headers, body: HttpBody.uint8Array(bytes, asset.mime) }), { discard: true });
            yield* owner.post(`/api/assets/${asset.id}/uploads/${attempt}`);
        }),
        { concurrency: 'unbounded', discard: true },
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
                    compatibilityDate: '2026-11-27',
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
    const [stored, identityEnv] = yield* Effect.all([Effect.promise(() => storage.ready), Identity.encodeEnv({ _tag: 'ForwardAuth', ...FORWARDED, logout: '/' }, [identities.owner[FORWARDED.email]])]);
    const database = join(state, 'portfolio.sqlite');
    const { client, ...app } = yield* startApp({
        outDir: builtApp(import.meta.resolve('@rasm/portfolio/package.json')).outDir,
        bundle: App.bundle,
        env: { LOG_LEVEL: 'warning', DB: database, BUCKET: STORAGE.bucket, AWS_ENDPOINT_URL_S3: new URL(CorePaths.R2_S3, stored).href, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: STORAGE.accessKeyId, AWS_SECRET_ACCESS_KEY: STORAGE.secretAccessKey, ...identityEnv },
    });
    yield* publish(client, content);
    const rows = yield* Effect.acquireDisposable(Effect.sync(() => new DatabaseSync(database, { timeout: 5000 })));
    const published = join(state, 'published.sqlite');
    rows.prepare('VACUUM INTO ?').run(published);
    rows.prepare('ATTACH ? AS published').run(published);
    const { clear, fill } = yield* decodeScripts(
        rows
            .prepare(
                `SELECT group_concat(format('DELETE FROM main."%w"', name), ';') AS clear, group_concat(format('INSERT INTO main."%w" (%s) SELECT %s FROM published."%w"', name, columns, columns, name), ';') AS fill
                FROM (SELECT t.name, group_concat(format('"%w"', c.name)) AS columns FROM sqlite_schema t, pragma_table_info(t.name) c WHERE t.type = 'table' AND t.name NOT GLOB 'sqlite_*' GROUP BY t.name)`,
            )
            .get(),
    );
    const work = { blank: clear, published: `${clear};${fill}` } as const;
    return { ...app, content, headers: identities, restore: (kept: keyof typeof work) => rows.exec(`BEGIN IMMEDIATE;${work[kept]};COMMIT`) };
}).pipe(Effect.provide(Layer.merge(layerNodeHttp, layer)));

// --- [FIXTURES] ------------------------------------------------------------------------

const PIXEL = Uint8Array.fromBase64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
const SHEET = Uint8Array.fromBase64(
    'JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA4NDIgNTk1XSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgL0Fubm90cyBbNiAwIFJdID4+CmVuZG9iago0IDAgb2JqCjw8IC9UeXBlIC9Gb250IC9TdWJ0eXBlIC9UeXBlMSAvQmFzZUZvbnQgL0hlbHZldGljYSA+PgplbmRvYmoKNSAwIG9iago8PCAvTGVuZ3RoIDQ2ID4+CnN0cmVhbQpCVCAvRjEgNzIgVGYgOTYgMjYwIFRkIChIYXJib3VyIHNlY3Rpb24pIFRqIEVUCmVuZHN0cmVhbQplbmRvYmoKNiAwIG9iago8PCAvVHlwZSAvQW5ub3QgL1N1YnR5cGUgL0xpbmsgL1JlY3QgWzk2IDYwIDI5NiAxMDBdIC9Cb3JkZXIgWzAgMCAwXSAvQSA8PCAvUyAvVVJJIC9VUkkgKGh0dHBzOi8vZXhhbXBsZS5jb20vaGFyYm91cikgPj4gPj4KZW5kb2JqCnhyZWYKMCA3CjAwMDAwMDAwMDAgNjU1MzUgZiAKMDAwMDAwMDAwOSAwMDAwMCBuIAowMDAwMDAwMDU4IDAwMDAwIG4gCjAwMDAwMDAxMTUgMDAwMDAgbiAKMDAwMDAwMDI1NyAwMDAwMCBuIAowMDAwMDAwMzI3IDAwMDAwIG4gCjAwMDAwMDA0MjMgMDAwMDAgbiAKdHJhaWxlcgo8PCAvU2l6ZSA3IC9Sb290IDEgMCBSID4+CnN0YXJ0eHJlZgo1NjIKJSVFT0YK',
);
const section = { id: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'image', name: 'harbour-section.png', mime: 'image/png', size: PIXEL.length, width: 1600, height: 1000 } as const;
const room = { id: '5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e', kind: 'image', name: 'reading-room.png', mime: 'image/png', size: PIXEL.length, width: 1200, height: 1800 } as const;
const panorama = { id: '8a4f2c6e-1b3d-4e5f-a7c9-0d2e4f6a8b1c', kind: 'image', name: 'harbour-panorama.png', mime: 'image/png', size: PIXEL.length, width: 4000, height: 1000 } as const;
const drawings = { id: '1d3f5b7a-9c2e-4a6b-8d0f-2b4c6e8a0c1e', kind: 'pdf', name: 'drawing-set.pdf', mime: 'application/pdf', size: SHEET.length, pages: [{ width: 842, height: 595 }] } as const;
const spare = { ...section, id: 'c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f', name: 'spare-section.png' } as const;
const content = {
    library: { placed: section, spare },
    files: [
        { asset: section, bytes: PIXEL },
        { asset: room, bytes: PIXEL },
        { asset: panorama, bytes: PIXEL },
        { asset: drawings, bytes: SHEET },
        { asset: spare, bytes: PIXEL },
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

const portfolio = appTest(serve).extend<{ readonly owner: Page; readonly restored: void; readonly work: 'blank' | 'published' }>({
    work: ['published', { option: true }],
    restored: [
        ({ app, work }, use) => {
            app.restore(work);
            return use();
        },
        { auto: true, box: true },
    ],
    owner: async ({ app: { origin }, browser }, use) => {
        await using context = await browser.newContext({ extraHTTPHeaders: identities.owner, baseURL: origin });
        await use(await context.newPage());
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { portfolio };
