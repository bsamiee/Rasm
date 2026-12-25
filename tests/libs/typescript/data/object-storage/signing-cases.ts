import { assert, type Vitest } from '@effect/vitest';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Effect, Option, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpServerRequest } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const { DeleteObject, GetObject, PutObject } = PresignedUrl.Request.cases;

// --- [OPERATIONS] ----------------------------------------------------------------------

const send = Effect.fnUntraced(function* ({ method, url, headers }: PresignedUrl, body?: string) {
    const request = HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body === undefined ? HttpBody.empty : HttpBody.text(body)), HttpClientRequest.setHeaders(headers));
    const response = yield* HttpClient.execute(request);
    return { status: response.status, body: yield* response.text, headers: response.headers };
});
const read = (key: string) =>
    ObjectStorage.use((storage) => storage.get(key)).pipe(
        Effect.flatMap(({ bytes }) => bytes),
        Effect.map((bytes) => new TextDecoder().decode(bytes)),
    );

// --- [TESTS] ---------------------------------------------------------------------------

const signingCases = (it: Vitest.MethodsNonLive<ObjectStorage | HttpClient.HttpClient>) => {
    it.effect(
        'lets a signed upload create its object once, and replace it where signed to',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const target = PutObject.make({ key: 'signed/once.txt' });
            const creating = yield* storage.sign(target);
            assert.isBelow((yield* send(creating, 'first')).status, 300);
            assert.isAtLeast((yield* send(creating, 'again')).status, 400);
            assert.strictEqual(yield* read(target.key), 'first');
            assert.isBelow((yield* send(yield* storage.sign(target, { overwrite: true }), 'second')).status, 300);
            assert.strictEqual(yield* read(target.key), 'second');
        }),
    );

    it.effect(
        'stores the attributes an upload was signed with',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const target = PutObject.make({ key: 'signed/described.csv' });
            const attributes = { contentType: 'text/csv', contentLanguage: 'fa', contentDisposition: 'inline', cacheControl: 'max-age=60', metadata: { title: 'plan' } };
            yield* send(yield* storage.sign(target, attributes), 'a,b');
            const held = yield* storage.head(target.key).pipe(Effect.flatMap(Effect.fromOption));
            assert.deepStrictEqual(Struct.pick(held, Struct.keys(attributes)), attributes);
        }),
    );

    it.effect(
        'lets a signed read read its object alone, under the headers it was signed to answer with',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('signed/read.txt', 'held');
            yield* storage.put('signed/other.txt', 'other');
            const signed = yield* storage.sign(GetObject.make({ key: 'signed/read.txt' }), { contentType: 'text/markdown', contentDisposition: 'attachment; filename="plan.md"' });
            const answer = yield* send(signed);
            const elsewhere = yield* send({ ...signed, url: signed.url.replace('read.txt', 'other.txt') });
            const written = yield* send({ ...signed, method: 'PUT', headers: { 'x-ms-blob-type': 'BlockBlob' } }, 'replaced');
            assert.deepStrictEqual([answer.status, answer.body, answer.headers['content-type'], answer.headers['content-disposition']], [200, 'held', 'text/markdown', 'attachment; filename="plan.md"']);
            assert.deepStrictEqual([elsewhere.status, written.status, yield* read('signed/read.txt')], [403, 403, 'held']);
        }),
    );

    it.effect(
        'answers a signed read as a download under the file name it was signed with',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('signed/plan.txt', 'held');
            const { headers } = yield* send(yield* storage.sign(GetObject.make({ key: 'signed/plan.txt', filename: 'Résumé "2026".txt' })));
            assert.match(headers['content-disposition'] ?? '', /^attachment;.*filename\*=UTF-8''R%C3%A9sum%C3%A9%20%222026%22\.txt/v);
        }),
    );

    it.effect(
        'lets a signed removal remove its object',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const target = DeleteObject.make({ key: 'signed/removed.txt' });
            yield* storage.put(target.key, 'held');
            assert.isBelow((yield* send(yield* storage.sign(target))).status, 300);
            assert.deepStrictEqual(yield* storage.head(target.key), Option.none());
        }),
    );

    it.effect(
        'signs a key of characters URLs reserve, for the origin its endpoint names',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = "signed/a!b'c(d)e*f g+h%i.txt";
            yield* storage.put(key, 'reserved');
            const signed = yield* storage.sign(GetObject.make({ key }));
            assert.deepStrictEqual([new URL(signed.url).origin, (yield* send(signed)).body], [(yield* storage.endpoint).origin, 'reserved']);
        }),
    );

    it.effect.each(['signed/a/../other.txt', 'signed/../../elsewhere/x'])(
        'refuses to sign key %s, which a URL resolves to another object',
        Effect.fnUntraced(function* (key) {
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(GetObject.make({ key }))));
            assert.deepStrictEqual([error.reason._tag, error.key], ['InvalidKey', key]);
        }),
    );

    it.effect(
        'redirects a request to a signed download where the caller prefers one',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('signed/offloaded.html', '<p>held</p>', { contentType: 'text/html', size: ByteSize.bytes(11) });
            const response = yield* storage.serve({ key: 'signed/offloaded.html', filename: 'plan.html' }, { preferSignedUrl: () => true }).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/offloaded.html'))));
            const location = yield* Effect.fromNullishOr(response.headers['location']);
            const download = yield* HttpClient.get(location);
            assert.deepStrictEqual([response.status, yield* download.text, download.headers['content-type']], [302, '<p>held</p>', 'application/octet-stream']);
            assert.match(download.headers['content-disposition'] ?? '', /^attachment; filename="?plan\.html"?$/v);
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { signingCases };
