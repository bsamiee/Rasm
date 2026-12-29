import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import type { Page } from '@playwright/test';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { builtApp } from '@rasm/testing/built-app';
import { appTest } from '@rasm/testing/playwright/app-test';
import { startApp } from '@rasm/testing/server/start-app';
import { startBucket } from '@rasm/testing/web/start-bucket';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Effect, FileSystem, Layer, Schema } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { publication } from '#/publication';

// --- [VALUES] --------------------------------------------------------------------------

const FORWARDED = { id: 'x-forwarded-user', email: 'x-forwarded-email' } as const;
const forwarded = (user: string) => ({ [FORWARDED.id]: user, [FORWARDED.email]: `${user}@portfolio.test` });
const identities = { owner: forwarded('owner'), signedIn: forwarded('signed-in'), write: { ...forwarded('owner'), 'sec-fetch-site': 'same-origin' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Upload = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeScripts = Schema.decodeUnknownEffect(Schema.Struct({ clear: Schema.String, fill: Schema.String }));

const publish = Effect.fnUntraced(function* (client: HttpClient.HttpClient) {
    const owner = client.pipe(HttpClient.mapRequest(HttpClientRequest.setHeaders(identities.write)), HttpClient.filterStatusOk);
    const storage = HttpClient.filterStatusOk(yield* HttpClient.HttpClient);
    const uploaded = yield* Effect.forEach(
        Object.values(publication.library),
        Effect.fnUntraced(function* ({ asset, bytes }) {
            const { attempt, objects } = yield* Effect.flatMap(owner.post('/api/assets', { body: HttpBody.jsonUnsafe(asset) }), HttpClientResponse.schemaBodyJson(Upload));
            const signed = yield* Effect.forEach(objects, ({ key }) => Effect.flatMap(owner.post(`/api/assets/${asset.id}/uploads/${attempt}/signatures`, { body: HttpBody.jsonUnsafe(PresignedUrl.Upload.cases.PutObject.make({ key })) }), HttpClientResponse.schemaBodyJson(PresignedUrl)));
            yield* Effect.forEach(signed, ({ url, headers }) => storage.put(url, { headers, body: HttpBody.uint8Array(bytes, asset.mime) }), { discard: true });
            yield* owner.post(`/api/assets/${asset.id}/uploads/${attempt}`);
            return { asset, bytes, objects };
        }),
        { concurrency: 'unbounded' },
    );
    yield* owner.put('/api/published', { headers: { 'if-match': '"0"' }, body: HttpBody.jsonUnsafe(publication.portfolio) });
    return uploaded;
});

const serve = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const state = yield* fs.makeTempDirectoryScoped({ prefix: 'portfolio-' });
    const [{ env, bucket }, identityEnv] = yield* Effect.all([startBucket({ name: 'portfolio', state }), Identity.encodeEnv({ _tag: 'ForwardAuth', ...FORWARDED, logout: '/' }, [identities.owner[FORWARDED.email]])]);
    const database = join(state, 'portfolio.sqlite');
    const { client, ...app } = yield* startApp({ outDir: builtApp(import.meta.resolve('@rasm/portfolio/package.json')).outDir, bundle: App.bundle, env: { LOG_LEVEL: 'warning', DB: database, BUCKET: 'portfolio', ...env, ...identityEnv } });
    const uploaded = yield* publish(client);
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
    return {
        ...app,
        restore: (kept: keyof typeof work) => rows.exec(`BEGIN IMMEDIATE;${work[kept]};COMMIT`),
        refill: async (id: string) => {
            await Promise.all(uploaded.filter(({ asset }) => asset.id === id).flatMap(({ asset, bytes, objects }) => objects.map(({ key }) => bucket.put(key, bytes, { httpMetadata: { contentType: asset.mime } }))));
        },
    };
}).pipe(Effect.provide(Layer.merge(layerNodeHttp, layer)));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = appTest(serve).extend<{ readonly owner: Page; readonly deleteAsset: (id: string) => Promise<number>; readonly restored: void; readonly work: 'blank' | 'published' }>({
    work: ['published', { option: true }],
    restored: [
        ({ app, work }, use) => {
            app.restore(work);
            return use();
        },
        { auto: true, box: true },
    ],
    deleteAsset: async ({ request, app }, use) => {
        await using deleted = new AsyncDisposableStack();
        await use(async (id) => {
            const response = await request.delete(`/api/assets/${id}`, { headers: identities.write });
            const deletion = response.ok() ? deleted.adopt(response, () => app.refill(id)) : response;
            return deletion.status();
        });
    },
    owner: async ({ app: { origin }, browser }, use) => {
        await using context = await browser.newContext({ extraHTTPHeaders: identities.owner, baseURL: origin });
        await use(await context.newPage());
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { identities, it };
