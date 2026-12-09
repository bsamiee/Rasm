import { assert, layer } from '@effect/vitest';
import { R2 } from '@rasm/object-storage/providers/r2';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { env } from 'cloudflare:workers';
import { Array, ByteSize, Effect, Option, Record } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const media = { mime: 'video/mp4', options: { disposition: 'inline', securityHeaders: () => ({ 'X-Content-Type-Options': 'nosniff' }) } } as const;
const code = { ok: 200, partial: 206, unchanged: 304, missing: 404 };
const content = Uint8Array.from({ length: 61 }, (_, index) => (index * 37) % 251);

// --- [OPERATIONS] ----------------------------------------------------------------------

const stored = (key: string, bytes: Uint8Array) => Effect.promise(() => env.BUCKET.put(key, bytes, { httpMetadata: { contentType: media.mime } }));
const read = Effect.fn('read')(function* (key: string, init: RequestInit = {}) {
    const response = HttpServerResponse.toWeb(yield* ObjectStorage.use((storage) => storage.serve({ key, mime: media.mime }, media.options)).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request(`https://storage.test/${key}`, init)))));
    return { status: response.status, headers: response.headers, body: yield* Effect.promise(() => response.bytes()) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(R2.layer({ bucket: env.BUCKET, name: 'objects' }), { excludeTestServices: true })('object storage over an R2 binding', (it) => {
    it.effect(
        'passes the method, range, and precondition of a request to the store, and sets the caller headers',
        Effect.fnUntraced(function* () {
            const [key, size] = ['media/served', content.length];
            const { httpEtag } = yield* Effect.flatMap(stored(key, content), Effect.fromNullishOr);
            const requests = {
                whole: [{}, code.ok, [0, size], null],
                head: [{ method: 'HEAD' }, code.ok, [0, 0], null],
                bounded: [{ headers: { range: 'bytes=1-8' } }, code.partial, [1, 9], `bytes 1-8/${size}`],
                unchanged: [{ headers: { 'if-none-match': httpEtag } }, code.unchanged, [0, 0], null],
            } as const;
            const served = yield* Effect.all(
                Record.map(requests, ([init]) => read(key, init)),
                { concurrency: 'unbounded' },
            );
            assert.deepStrictEqual(
                Record.map(requests, (_, name) => [served[name].status, served[name].headers.get('content-range'), Array.fromIterable(served[name].body)]),
                Record.map(requests, ([, expected, [start, end], range]) => [expected, range, Array.fromIterable(content.subarray(start, end))]),
            );
            assert.deepStrictEqual([Array.map(['content-type', 'content-disposition', 'x-content-type-options', 'accept-ranges', 'etag'], (name) => served.whole.headers.get(name)), (yield* read(`${key}/absent`)).status], [[media.mime, media.options.disposition, 'nosniff', 'bytes', httpEtag], code.missing]);
        }),
    );

    it.effect(
        'states the size and type of a stored object and none once it is removed',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'media/stated';
            yield* stored(key, content.subarray(0, 13));
            const stat = storage.head(key).pipe(Effect.map(Option.map(({ size, contentType }) => ({ size: ByteSize.toNumberUnsafe(size), contentType }))));
            const before = yield* stat;
            yield* storage.delete(key);
            assert.deepStrictEqual([before, yield* stat], [Option.some({ size: 13, contentType: media.mime }), Option.none()]);
        }),
    );
});
