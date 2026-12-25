import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { builtApp } from '@rasm/testing/built-app';
import { startApp } from '@rasm/testing/server/start-app';
import { startWorkerd } from '@rasm/testing/server/start-workerd';
import { startBucket } from '@rasm/testing/web/start-bucket';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Array, type Cause, Context, Effect, FileSystem, Layer, Option, Record, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpMethod } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const app = builtApp(import.meta.resolve('@rasm/portfolio/package.json'));

// --- [HOSTS]

const provider = { _tag: 'ForwardAuth', id: 'x-forwarded-user', email: 'x-forwarded-email', logout: '/' } as const;
const owner = { 'x-forwarded-user': 'owner', 'x-forwarded-email': 'owner@portfolio.test', 'sec-fetch-site': 'same-origin' } as const;
const folder = FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());
const hosts = {
    Node: (state: string, identity: Readonly<Record<string, string>>) =>
        startApp({ outDir: app.outDir, bundle: App.bundle, env: { LOG_LEVEL: 'warning', DB: join(state, 'portfolio.sqlite'), BUCKET: 'portfolio', AWS_ENDPOINT_URL_S3: 'https://storage.example', AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: 'portfolio', AWS_SECRET_ACCESS_KEY: 'portfolio', ...identity } }),
    workerd: (state: string, identity: Readonly<Record<string, string>>) => startWorkerd({ root: app.root, state, env: { LOG_LEVEL: 'warning', ...identity } }),
};

const start = Effect.fnUntraced(function* (state: string) {
    const [identity, web] = yield* Effect.all([Identity.encodeEnv(provider, [owner['x-forwarded-email']]), HttpClient.HttpClient]);
    const { env, bucket } = yield* startBucket({ name: 'portfolio', state });
    const { client } = yield* startApp({ outDir: app.outDir, bundle: App.bundle, env: { LOG_LEVEL: 'warning', DB: join(state, 'portfolio.sqlite'), BUCKET: 'portfolio', ...env, ...identity } });
    const send = Effect.fnUntraced(function* (method: HttpMethod.HttpMethod, path: string, { as = owner, headers = {}, body }: { readonly as?: Readonly<Record<string, string>>; readonly headers?: Readonly<Record<string, string>>; readonly body?: unknown } = {}) {
        const answer = yield* client.execute(HttpClientRequest.make(method)(path).pipe(HttpClientRequest.setHeaders({ ...as, ...headers }), HttpClientRequest.setBody(body === undefined ? HttpBody.empty : HttpBody.jsonUnsafe(body))));
        return { status: answer.status, etag: answer.headers['draft-etag'], body: yield* decodeBody(yield* answer.text) };
    });
    const begin = (file: Readonly<Record<string, unknown>>) => Effect.flatMap(send('POST', '/api/assets', { body: file }), ({ status, body }) => Effect.map(decodeAttempt(body), (attempt) => ({ status, ...attempt })));
    const arrive = (key: string, contentType: string, bytes = PIXEL) => Effect.promise(() => bucket.put(key, bytes, { httpMetadata: { contentType } }));
    const complete = (id: string, attempt: string) => Effect.map(send('POST', `/api/assets/${id}/uploads/${attempt}`), Struct.pick(['status', 'body']));
    return {
        arrive,
        begin,
        bucket,
        complete,
        send,
        put: Effect.fnUntraced(function* (id: string, attempt: string, key: string) {
            const signed = yield* send('POST', `/api/assets/${id}/uploads/${attempt}/signatures`, { body: PresignedUrl.Upload.cases.PutObject.make({ key }) });
            return yield* signed.status === 200 ? Effect.flatMap(decodeSigned(signed.body), ({ url, headers }) => Effect.map(web.put(url, { headers, body: HttpBody.uint8Array(PIXEL, 'image/png') }), Struct.get('status'))) : Effect.succeed(signed.status);
        }),
        store: Effect.fnUntraced(function* (file: { readonly mime: string; readonly placeholder?: unknown }) {
            const id = SecureRandom.uuidV7Unsafe();
            const { attempt, objects } = yield* begin({ id, ...file });
            yield* Effect.forEach(objects, ({ key }) => arrive(key, key === attempt ? file.mime : 'image/png'));
            assert.strictEqual((yield* complete(id, attempt)).status, 204);
            return id;
        }),
    };
});
class Site extends Context.Service<Site>()('@rasm/test-portfolio/server/main.test/Site', { make: Effect.flatMap(folder, start) }) {
    static readonly layer = Layer.effect(Site, Site.make).pipe(Layer.provideMerge([layerNodeHttp, layer]));
}

const decodeBody = Schema.decodeEffect(Schema.Union([Schema.fromJsonString(Schema.Unknown), Schema.String]));
const decodeAttempt = Schema.decodeUnknownEffect(Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String })) }));
const decodeSigned = Schema.decodeUnknownEffect(PresignedUrl);
const decodeText = Schema.decodeUnknownEffect(Schema.String);
const decodeLibrary = Schema.decodeUnknownEffect(Schema.Struct({ assets: Schema.Record(Schema.String, Schema.Struct({ placeholder: Schema.optionalKey(Schema.Struct({ hash: Schema.String })) })) }));

// --- [LIBRARY]

const PIXEL = Uint8Array.fromBase64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
const files = { section: { kind: 'image', name: 'section.png', mime: 'image/png', size: PIXEL.length, width: 1600, height: 1000, renditions: [{ width: 320, size: PIXEL.length, mime: 'image/png' }] }, room: { kind: 'image', name: 'room.png', mime: 'image/png', size: PIXEL.length, width: 1200, height: 1800 } } as const;
const placeholder = { hash: '1QcSHQRnh493V4dIh4eXh1h4kJUI' } as const;
const drawings = {
    kind: 'pdf',
    name: 'set.pdf',
    mime: 'application/pdf',
    size: PIXEL.length,
    pages: [
        { width: 842, height: 595 },
        { width: 842, height: 595, renditions: [{ width: 320, size: PIXEL.length, mime: 'image/png' }] },
    ],
} as const;
const File = Schema.Literals(Struct.keys(files));
const Command = Schema.TaggedUnion({ Begin: { file: File }, Put: { file: File, attempt: Schema.Natural, whole: Schema.Boolean }, Complete: { file: File, attempt: Schema.Natural }, Discard: { file: File }, Delete: { file: File }, Publish: { files: Schema.Array(File).check(Schema.isUnique()) } });

interface Held {
    readonly stored: Option.Option<string>;
    readonly attempts: Record.ReadonlyRecord<string, readonly string[]>;
}

interface Library {
    readonly begun: Record.ReadonlyRecord<typeof File.Type, readonly { readonly attempt: string; readonly keys: readonly string[] }[]>;
    readonly held: Record.ReadonlyRecord<string, Held>;
    readonly placed: readonly (typeof File.Type)[];
    readonly etag: string;
}

const placing = (assetIds: readonly string[]) => ({ entries: assetIds.length === 0 ? [] : [{ id: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'project', title: 'Harbour Library', compositions: assetIds.map((assetId) => ({ id: assetId, items: [{ kind: 'image', assetId, role: 'drawing' }] })) }] });

const walk = Effect.fnUntraced(function* (commands: readonly (typeof Command.Type)[]) {
    const { begin, bucket, complete, put, send } = yield* Site;
    const ids = Record.map(files, () => SecureRandom.uuidV7Unsafe());
    const past = ({ begun }: Library, file: typeof File.Type, attempt: number) => Effect.fromOption(Array.get(begun[file], attempt % Math.max(1, begun[file].length)));
    const status = (answer: ReturnType<typeof send>) => Effect.map(answer, Struct.get('status'));
    const step = Command.match({
        Begin: ({ file }) =>
            Effect.fnUntraced(function* (library: Library) {
                const { stored, attempts } = Option.getOrElse(Record.get(library.held, file), (): Held => ({ stored: Option.none(), attempts: {} }));
                const opened = Option.orElse(stored, () => Array.head(Record.keys(attempts)));
                const known = Array.findFirst(library.begun[file], ({ attempt }) => Option.contains(opened, attempt));
                const answer = yield* begin({ id: ids[file], ...files[file] });
                const answered = answer.objects.map(({ key }) => key);
                const { attempt, keys } = Option.getOrElse(known, () => ({ attempt: answer.attempt, keys: answered }));
                const arrived = Option.getOrElse(Record.get(attempts, attempt), () => []);
                assert.deepStrictEqual({ status: answer.status, attempt: answer.attempt, whole: keys.length, missing: answered }, { status: 200, attempt, whole: { section: 2, room: 1 }[file], missing: Option.isSome(stored) ? [] : Array.difference(keys, arrived) });
                return { ...library, begun: Option.isSome(known) ? library.begun : { ...library.begun, [file]: [...library.begun[file], { attempt, keys }] }, held: Record.set(library.held, file, { stored, attempts: Record.set(attempts, attempt, arrived) }) };
            }),
        Put: ({ file, attempt: index, whole }) =>
            Effect.fnUntraced(function* (library: Library) {
                const { attempt, keys } = yield* past(library, file, index);
                const sent = whole ? keys : keys.slice(0, 1);
                const open = Option.filter(Record.get(library.held, file), ({ stored }) => Option.isNone(stored));
                const arrived = Option.flatMap(open, ({ attempts }) => Record.get(attempts, attempt));
                assert.deepStrictEqual(
                    yield* Effect.forEach(sent, (key) => put(ids[file], attempt, key)),
                    sent.map((key) => Option.match(arrived, { onNone: () => 400, onSome: (there) => (there.includes(key) ? 412 : 200) })),
                );
                return { ...library, held: Option.match(Option.all([open, arrived]), { onNone: () => library.held, onSome: ([{ stored, attempts }, there]) => Record.set(library.held, file, { stored, attempts: Record.set(attempts, attempt, Array.union(there, sent)) }) }) };
            }),
        Complete: ({ file, attempt: index }) =>
            Effect.fnUntraced(function* (library: Library) {
                const { attempt, keys } = yield* past(library, file, index);
                const known = Option.filter(Record.get(library.held, file), ({ attempts }) => Record.has(attempts, attempt));
                const next = Option.map(known, ({ stored, attempts }) => ({ attempts, stored: Option.orElse(stored, () => (attempts[attempt]?.length === keys.length ? Option.some(attempt) : Option.none())) }));
                const kept = Option.map(next, ({ stored, attempts }) => ({ stored, attempts: Option.match(stored, { onNone: () => attempts, onSome: (only) => Record.filter(attempts, (_, one) => one === only) }) }));
                assert.strictEqual((yield* complete(ids[file], attempt)).status, Option.match(next, { onNone: () => 409, onSome: ({ stored }) => (Option.isSome(stored) ? 204 : 400) }));
                return { ...library, held: Option.match(kept, { onNone: () => library.held, onSome: (changed) => Record.set(library.held, file, changed) }) };
            }),
        Discard: ({ file }) =>
            Effect.fnUntraced(function* (library: Library) {
                const held = Record.get(library.held, file);
                assert.strictEqual(yield* status(send('POST', `/api/assets/${ids[file]}/discard`)), Option.isSome(held) ? 204 : 404);
                return {
                    ...library,
                    held: held.pipe(
                        Option.flatMap(({ stored, attempts }) => Option.map(stored, (kept) => ({ stored, attempts: Record.filter(attempts, (_, attempt) => attempt === kept) }))),
                        Option.match({ onNone: () => Record.remove(library.held, file), onSome: (kept) => Record.set(library.held, file, kept) }),
                    ),
                };
            }),
        Delete: ({ file }) =>
            Effect.fnUntraced(function* (library: Library) {
                const placed = library.placed.includes(file);
                assert.strictEqual(yield* status(send('DELETE', `/api/assets/${ids[file]}`)), Option.match(Record.get(library.held, file), { onNone: () => 404, onSome: () => (placed ? 409 : 204) }));
                return placed ? library : { ...library, held: Record.remove(library.held, file) };
            }),
        Publish: ({ files: shown }) =>
            Effect.fnUntraced(function* (library: Library) {
                const answer = yield* send('PUT', '/api/published', { headers: { 'if-match': library.etag }, body: placing(shown.map((file) => ids[file])) });
                const placements = shown.flatMap((file, index) => (Option.exists(Record.get(library.held, file), ({ stored }) => Option.isSome(stored)) ? [] : [{ path: ['entries', 0, 'compositions', index, 'items', 0, 'assetId'], assetId: ids[file] }]));
                const accepted = placements.length === 0;
                assert.deepStrictEqual(Struct.pick(answer, ['status', 'body']), accepted ? { status: 204, body: '' } : { status: 409, body: { _tag: 'PlacementConflict', placements } });
                return accepted ? { ...library, placed: shown, etag: answer.etag ?? library.etag } : library;
            }),
    });
    const seen = Effect.all({
        bucket: Effect.map(
            Effect.promise(() => bucket.list()),
            ({ objects }) => objects.map(({ key }) => key).toSorted(),
        ),
        uploads: Effect.map(send('GET', '/api/assets/recovery'), Struct.get('body')),
        owner: Effect.all(Record.map(ids, (id) => status(send('GET', `/api/assets/${id}`)))),
        visitor: Effect.all(Record.map(ids, (id) => status(send('GET', `/api/assets/${id}`, { as: {} })))),
    });
    const expected = ({ held, placed }: Library) => ({
        bucket: Record.values(held)
            .flatMap(({ attempts }) => Record.values(attempts).flat())
            .toSorted(),
        uploads: Struct.keys(files).flatMap((file) => Option.toArray(Record.get(held, file)).flatMap(({ stored, attempts }) => (Record.keys(attempts).every((attempt) => Option.contains(stored, attempt)) ? [] : [{ id: ids[file], name: files[file].name, status: Option.isSome(stored) ? 'leftover' : 'incomplete' }]))),
        owner: Record.map(files, (_, file) => (Option.exists(Record.get(held, file), ({ stored }) => Option.isSome(stored)) ? 200 : 404)),
        visitor: Record.map(files, (_, file) => (placed.includes(file) ? 200 : 404)),
    });
    const { etag = '"0"' } = yield* send('GET', '/api/draft');
    const empty = Effect.gen(function* () {
        const draft = yield* send('GET', '/api/draft');
        yield* send('PUT', '/api/published', { headers: { 'if-match': draft.etag ?? etag }, body: {} });
        yield* Effect.forEach(Record.values(ids), (id) => send('DELETE', `/api/assets/${id}`));
    });
    yield* Effect.reduce(
        commands,
        (): Library => ({ begun: { section: [], room: [] }, held: {}, placed: [], etag }),
        Effect.fnUntraced(function* (library, command) {
            const stepped: Effect.Effect<Library, Cause.NoSuchElementError | HttpClientError.HttpClientError | Schema.SchemaError> = step(command)(library);
            const next = yield* Effect.catchTag(stepped, 'NoSuchElementError', () => Effect.succeed(library));
            assert.deepStrictEqual(yield* seen, expected(next));
            return next;
        }),
    ).pipe(Effect.ensuring(Effect.ignore(empty)));
});

const released = { shown: '0b0f7a52-6a0e-4b0e-9d59-6f0f3c1f7a11', open: '5d0c1a7e-2f3b-4c11-8a77-3f1f5f9b2c22', leaving: '9e1d2b8f-4a5c-4d22-9b88-4a2a6a0c3d33' } as const;
const restore = (file: string) =>
    Effect.sync(() => {
        using database = new DatabaseSync(file);
        database.exec(`DROP TABLE IF EXISTS documents;
DROP TABLE IF EXISTS assets;
CREATE TABLE "documents" /* {"origin":"documents","generation":0} */ ("state" /* {"origin":"state","generation":0,"digest":"2f291c4451ddf045c11707be4e76acce7fe3e1c4bb1c747873d2f84c04bd5a67"} */ TEXT NOT NULL CHECK ("state" IN ('draft', 'published')),"body" /* {"origin":"body","generation":0,"digest":"3b6976a1196688f809b40df1c8f6923e61ba8289a1ce00e2cb1965596f7485bf"} */ TEXT NOT NULL CHECK (json_valid("body")),"revision" /* {"origin":"revision","generation":0,"digest":"8831876248e7124c65ed059aa7bd9536bbb2fc65dc4ca5289f273b72fbc3b20a"} */ INTEGER NOT NULL DEFAULT 0 CHECK ("revision" BETWEEN -9007199254740991 AND 9007199254740991 AND "revision" >= 0),PRIMARY KEY ("state")) STRICT;
CREATE TABLE "assets" /* {"origin":"assets","generation":0} */ ("id" /* {"origin":"id","generation":0,"digest":"b97f245654879cf7b0d00d2b2b51afa759281465e96133ca8d751845ab3886b2"} */ TEXT NOT NULL,"body" /* {"origin":"body","generation":0,"digest":"3b6976a1196688f809b40df1c8f6923e61ba8289a1ce00e2cb1965596f7485bf"} */ TEXT NOT NULL CHECK (json_valid("body")),"object_key" /* {"origin":"object_key","generation":0,"digest":"e6d45637b0a959de2600bc363609d446df3da150b5d806bc161d641f921502d8"} */ TEXT AS ("body" ->> '$."objectKey"') VIRTUAL,"removing" /* {"origin":"removing","generation":0,"digest":"c7119b8fffd0e7dfbb13d73c2d774eaf0d93e35f6427b1f47c2ed2a8a3542fe0"} */ INTEGER AS ("body" ->> '$."removing"') VIRTUAL,"uploads" /* {"origin":"uploads","generation":0,"digest":"3578c6db63d6b6e50ed297daa6ba14b7986aa56118936497a14a88830a4339fe"} */ TEXT AS ("body" -> '$."uploads"') VIRTUAL,"available" /* {"origin":"available","generation":0,"digest":"0fa3288cb606edcc553284f3c72604de06427b682499d3c3045d52f2b280c520"} */ INTEGER AS ("object_key" IS NOT NULL AND ("removing" IN (1)) IS NOT TRUE) VIRTUAL NOT NULL,PRIMARY KEY ("id")) STRICT;
INSERT INTO assets (id, body) VALUES
('${released.shown}', '{"name":"room.png","size":70,"kind":"image","mime":"image/png","width":1200,"height":1800,"uploads":[{"id":"shown","discard":false,"objects":[{"key":"shown"}]}],"objectKey":"shown"}'),
('${released.open}', '{"name":"section.png","size":70,"kind":"image","mime":"image/png","width":1600,"height":1000,"renditions":[{"width":320,"size":70,"mime":"image/png"}],"uploads":[{"id":"open","discard":false,"objects":[{"key":"open/320","width":320},{"key":"open"}]}]}'),
('${released.leaving}', '{"name":"plan.png","size":70,"kind":"image","mime":"image/png","width":1600,"height":1000,"renditions":[{"width":320,"size":70,"mime":"image/png"}],"uploads":[{"id":"leaving","discard":true,"objects":[{"key":"leaving/320","width":320},{"key":"leaving"}]}],"objectKey":"leaving","removing":true}');
INSERT INTO documents (state, body, revision) VALUES ('published', '{"hero":{"kind":"image","assetId":"${released.shown}","role":"drawing"}}', 4), ('draft', '{"hero":{"kind":"image","assetId":"${released.shown}","role":"drawing"}}', 4);`);
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true, timeout: '1 minute' })('built server', (methods) => {
    methods.effect.each(['Node', 'workerd'] as const)(
        'answers its probes, its page, the script that page names and an address it does not have on %s',
        Effect.fnUntraced(function* (host) {
            const [state, identity] = yield* Effect.all([folder, Identity.encodeEnv(provider)]);
            const { client } = yield* hosts[host](state, identity);
            assert.deepStrictEqual(yield* Effect.forEach(Record.values(App.probes), (path) => Effect.map(client.get(path), Struct.get('status'))), [204, 204]);
            const page = yield* client.get('/');
            const html = yield* page.text;
            const nonce = /'nonce-(?<nonce>[^']+)'/v.exec(page.headers['content-security-policy'] ?? '')?.groups?.['nonce'];
            const inline = html
                .matchAll(/<script(?<attributes>[^>]*)>/gv)
                .flatMap(({ groups: { attributes = '' } = {} }) => (attributes.includes(' src=') ? [] : [{ type: /type="(?<type>[^"]+)"/v.exec(attributes)?.groups?.['type'], allowed: attributes.includes(` nonce="${nonce}"`) }]))
                .toArray();
            assert.deepStrictEqual({ status: page.status, inline }, { status: 200, inline: ['importmap', 'application/json'].map((type) => ({ type, allowed: true })) }, html);
            yield* validateHtml(html);
            const script = yield* Effect.fromNullishOr(/<script [^>]*src="(?<src>[^"]+)"/v.exec(html)?.groups?.['src']).pipe(Effect.flatMap((src) => client.get(src)));
            assert.strictEqual(script.status, 200);
            const unknown = yield* client.get('/works/harbour');
            const missing = yield* unknown.text;
            assert.deepStrictEqual({ status: unknown.status, title: /<title[^>]*>(?<title>[^<]*)/v.exec(missing)?.groups?.['title'] }, { status: 404, title: 'Page not found · Portfolio' });
            yield* validateHtml(missing);
        }),
    );
});

it.layer(Site.layer, { excludeTestServices: true, timeout: '1 minute' })('library of files', (methods) => {
    methods.effect.prop('holds what its uploads, removals and placements leave, in its lists, its answers and its bucket', { commands: Schema.Array(Command).check(Schema.isMaxLength(16)) }, ({ commands }) => walk(commands), { arbitrary: { runs: 40 } });
});

it.layer(Site.layer, { excludeTestServices: true, timeout: '1 minute' })('answers of the server', (methods) => {
    methods.effect(
        'keeps drafts from everyone but the owner, and a write from another site even from the owner',
        Effect.fnUntraced(function* () {
            const { send } = yield* Site;
            const guest = { 'x-forwarded-user': 'guest', 'x-forwarded-email': 'guest@portfolio.test' };
            const { etag = '"0"' } = yield* send('GET', '/api/draft');
            const save = (site: string) => send('PUT', '/api/draft', { headers: { 'if-match': etag, 'sec-fetch-site': site }, body: {} });
            assert.deepStrictEqual(yield* Effect.map(Effect.all([send('GET', '/api/draft', { as: {} }), send('GET', '/api/draft', { as: guest }), send('GET', '/api/draft'), save('cross-site'), save('same-origin')]), (answers) => answers.map(Struct.get('status'))), [401, 403, 200, 403, 204]);
        }),
    );

    methods.effect.each([
        { fault: 'a file that never arrived', reason: 'Missing' },
        { fault: 'a file cut short', reason: 'Mismatch', sent: { type: 'image/png', bytes: PIXEL.slice(1) } },
        { fault: 'a file of another type', reason: 'Mismatch', sent: { type: 'image/webp', bytes: PIXEL } },
    ] as const)(
        'names $fault when an upload completes, takes it again as a new upload where the store holds another file, and completes once it is there',
        Effect.fnUntraced(function* ({ reason, sent }) {
            const { arrive, begin, bucket, complete } = yield* Site;
            const id = SecureRandom.uuidV7Unsafe();
            const { attempt } = yield* begin({ id, ...files.section });
            yield* arrive(attempt, 'image/png');
            yield* sent === undefined ? Effect.void : arrive(`${attempt}/320`, sent.type, sent.bytes);
            assert.deepStrictEqual(yield* complete(id, attempt), { status: 400, body: { _tag: 'UploadRefused', reason, keys: [`${attempt}/320`] } });
            const again = yield* begin({ id, ...files.section });
            assert.deepStrictEqual({ same: again.attempt === attempt, missing: again.objects.map(({ key }) => key) }, reason === 'Missing' ? { same: true, missing: [`${attempt}/320`] } : { same: false, missing: [`${again.attempt}/320`, again.attempt] });
            yield* Effect.forEach(again.objects, ({ key }) => arrive(key, 'image/png'));
            assert.deepStrictEqual(yield* complete(id, again.attempt), { status: 204, body: '' });
            assert.deepStrictEqual((yield* Effect.promise(() => bucket.list({ prefix: attempt }))).objects.length, reason === 'Missing' ? 2 : 0);
        }),
    );

    methods.effect(
        'takes up an upload whose first try said less of its file, and keeps what the second adds',
        Effect.fnUntraced(function* () {
            const { arrive, begin, complete, send } = yield* Site;
            const id = SecureRandom.uuidV7Unsafe();
            yield* begin({ id, ...files.room });
            const { attempt } = yield* begin({ id, ...files.room, placeholder });
            yield* arrive(attempt, 'image/png');
            assert.strictEqual((yield* complete(id, attempt)).status, 204);
            const { assets } = yield* Effect.flatMap(send('GET', '/api/draft'), ({ body }) => decodeLibrary(body));
            assert.deepStrictEqual(assets[id]?.placeholder, placeholder);
        }),
    );

    methods.effect(
        'signs no key an upload did not name',
        Effect.fnUntraced(function* () {
            const { begin, send } = yield* Site;
            const id = SecureRandom.uuidV7Unsafe();
            const { attempt } = yield* begin({ id, ...files.section });
            const { status, body } = yield* send('POST', `/api/assets/${id}/uploads/${attempt}/signatures`, { body: PresignedUrl.Upload.cases.PutObject.make({ key: `${attempt}/640` }) });
            assert.deepStrictEqual({ status, body }, { status: 400, body: { _tag: 'UploadRefused', reason: 'Unknown', keys: [`${attempt}/640`] } });
        }),
    );

    methods.effect.each([
        { fault: 'a file nobody uploaded', placement: () => ({ kind: 'pdf', assetId: SecureRandom.uuidV7Unsafe(), page: 1 }) },
        { fault: 'a file of another kind', placement: (assetId: string) => ({ kind: 'video', assetId }) },
        { fault: 'a sheet past the last', placement: (assetId: string) => ({ kind: 'pdf', assetId, page: 3 }) },
    ])(
        'names where a document places $fault, and stores nothing of it',
        Effect.fnUntraced(function* ({ placement }) {
            const { send, store } = yield* Site;
            const assetId = yield* store(drawings);
            const before = yield* send('GET', '/api/draft');
            const refused = placement(assetId);
            const id = SecureRandom.uuidV7Unsafe();
            const body = { entries: [{ id, kind: 'project', title: 'Harbour Library', compositions: [{ id, items: [{ kind: 'pdf', assetId, page: 2 }, refused] }] }] };
            const expected = { status: 409, body: { _tag: 'PlacementConflict', placements: [{ path: ['entries', 0, 'compositions', 0, 'items', 1, 'assetId'], assetId: refused.assetId }] } };
            assert.deepStrictEqual(yield* Effect.forEach(['/api/draft', '/api/published'], (path) => Effect.map(send('PUT', path, { headers: { 'if-match': before.etag ?? '"0"' }, body }), Struct.pick(['status', 'body']))), [expected, expected]);
            assert.deepStrictEqual(yield* send('GET', '/api/draft'), before);
        }),
    );

    methods.effect(
        'refuses a draft written over a newer one, and answers a repeated write as the first',
        Effect.fnUntraced(function* () {
            const { send } = yield* Site;
            const { etag = '"0"' } = yield* send('GET', '/api/draft');
            const save = (name: string) => send('PUT', '/api/draft', { headers: { 'if-match': etag }, body: { name } });
            const name = SecureRandom.uuidV7Unsafe();
            const saved = yield* save(name);
            const revision = Number(etag.slice(1, -1)) + 1;
            assert.deepStrictEqual(saved, { status: 204, etag: `"${revision}"`, body: '' });
            assert.deepStrictEqual(yield* save(name), saved);
            assert.deepStrictEqual(Struct.pick(yield* save('Second tab'), ['status', 'body']), { status: 412, body: { _tag: 'PreconditionFailed', revision } });
        }),
    );

    methods.effect(
        'shows a visitor what is published, its covers as pictures in their colors and its sheets by number and width among it, and keeps an untitled entry a draft',
        Effect.fnUntraced(function* () {
            const { send, store } = yield* Site;
            const [assetId, setId] = yield* Effect.all([store({ ...files.section, placeholder }), store(drawings)]);
            const { etag = '"0"' } = yield* send('GET', '/api/draft');
            const cover = { kind: 'image', assetId, role: 'drawing' };
            const entries = [
                { id: SecureRandom.uuidV7Unsafe(), kind: 'project', title: 'Harbour Library', cover },
                { id: SecureRandom.uuidV7Unsafe(), kind: 'study', title: 'Tide Archive', compositions: [{ id: SecureRandom.uuidV7Unsafe(), items: [{ kind: 'pdf', assetId: setId, page: 2 }] }] },
            ];
            const published = yield* send('PUT', '/api/published', { headers: { 'if-match': etag }, body: { name: 'Studio Rasm', introduction: 'Housing and civic buildings', entries } });
            const untitled = { headers: { 'if-match': published.etag ?? etag }, body: { name: 'Studio Rasm', entries: [{ id: SecureRandom.uuidV7Unsafe(), kind: 'project' }] } };
            assert.deepStrictEqual([published.status, (yield* send('PUT', '/api/published', untitled)).status, (yield* send('PUT', '/api/draft', untitled)).status], [204, 400, 204]);
            assert.deepStrictEqual(yield* Effect.forEach(['', '/320?sheet=2', '/320?sheet=1', '/640?sheet=2', '/320'], (address) => Effect.map(send('GET', `/api/assets/${setId}${address}`, { as: {} }), Struct.get('status'))), [200, 200, 404, 404, 404]);
            const html = yield* Effect.flatMap(send('GET', '/', { as: {} }), ({ body }) => decodeText(body));
            const texts = (pattern: RegExp) => Array.fromIterable(html.matchAll(pattern)).map(({ groups }) => groups?.['text']);
            assert.deepStrictEqual(
                { titles: texts(/<title[^>]*>(?<text>[^<]*)<\/title>/gv), descriptions: texts(/<meta(?=[^>]* name="description")[^>]* content="(?<text>[^"]*)"/gv), entries: texts(/<h3[^>]*>(?<text>[^<]*)<\/h3>/gv), pictures: texts(/<img[^>]* src="(?<text>[^"]*)"/gv) },
                { titles: ['Studio Rasm · Architecture'], descriptions: ['Housing and civic buildings'], entries: ['Harbour Library', 'Tide Archive'], pictures: [`/api/assets/${assetId}`] },
            );
            assert.match(html, /<img[^>]* style="[^"]*--media-placeholder:\s*url\(/v);
        }),
    );
});

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true, timeout: '1 minute' })('library of the release before', (methods) => {
    methods.effect(
        'opens with its published files, its open uploads and a removal that stopped halfway, and finishes both',
        Effect.fnUntraced(function* () {
            const state = yield* folder;
            yield* restore(join(state, 'portfolio.sqlite'));
            const { arrive, bucket, complete, send } = yield* start(state);
            yield* Effect.forEach(['shown', 'open/320', 'open', 'leaving'], (key) => arrive(key, 'image/png'));
            const uploads = Effect.map(send('GET', '/api/assets/recovery'), Struct.get('body'));
            assert.deepStrictEqual(yield* uploads, [
                { id: released.open, name: 'section.png', status: 'incomplete' },
                { id: released.leaving, name: 'plan.png', status: 'removing' },
            ]);
            assert.deepStrictEqual({ visitor: (yield* send('GET', `/api/assets/${released.shown}`, { as: {} })).status, revision: (yield* send('GET', '/api/draft')).etag }, { visitor: 200, revision: '"4"' });
            assert.deepStrictEqual([(yield* complete(released.open, 'open')).status, (yield* send('DELETE', `/api/assets/${released.leaving}`)).status], [204, 204]);
            assert.deepStrictEqual({ uploads: yield* uploads, bucket: (yield* Effect.promise(() => bucket.list())).objects.map(({ key }) => key) }, { uploads: [], bucket: ['open', 'open/320', 'shown'] });
        }),
    );

    methods.effect(
        'opens in the database of a Worker, and finishes the removal',
        Effect.fnUntraced(function* () {
            const [state, identity] = yield* Effect.all([folder, Identity.encodeEnv(provider, [owner['x-forwarded-email']])]);
            yield* Effect.scoped(Effect.flatMap(hosts.workerd(state, identity), ({ client }) => client.get('/')));
            const stored = yield* FileSystem.FileSystem.use((disk) => disk.readDirectory(state, { recursive: true }));
            const database = stored.find((file) => /[\/\\]d1[\/\\].*\.sqlite$/v.test(file) && !file.endsWith('metadata.sqlite'));
            yield* Effect.flatMap(Effect.fromNullishOr(database), (file) => restore(join(state, file)));
            const { client } = yield* hosts.workerd(state, identity);
            const uploads = client.get('/api/assets/recovery', { headers: owner }).pipe(Effect.flatMap(({ json }) => json));
            assert.deepStrictEqual(yield* uploads, [
                { id: released.open, name: 'section.png', status: 'incomplete' },
                { id: released.leaving, name: 'plan.png', status: 'removing' },
            ]);
            const page = yield* Effect.flatMap(client.get('/'), ({ text }) => text);
            const draft = yield* client.get('/api/draft', { headers: owner });
            assert.deepStrictEqual({ hero: page.includes(`src="/api/assets/${released.shown}"`), revision: draft.headers['draft-etag'] }, { hero: true, revision: '"4"' });
            assert.strictEqual((yield* client.del(`/api/assets/${released.leaving}`, { headers: owner })).status, 204);
            assert.deepStrictEqual(yield* uploads, [{ id: released.open, name: 'section.png', status: 'incomplete' }]);
        }),
    );
});
