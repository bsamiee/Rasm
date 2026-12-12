import { assert, expect, layer } from '@effect/vitest';
import { R2 } from '@rasm/object-storage/providers/r2';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { env } from 'cloudflare:workers';
import { Array, ByteSize, Effect, Option, Predicate, Record, Stream } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const media = { mime: 'video/mp4', options: { disposition: 'inline', securityHeaders: () => ({ 'X-Content-Type-Options': 'nosniff' }) } } as const;
const code = { ok: 200, partial: 206, unchanged: 304, missing: 404 };
const content = Uint8Array.from({ length: 61 }, (_, index) => (index * 37) % 251);

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fn('read')(function* (key: string, init: RequestInit = {}) {
    const response = HttpServerResponse.toWeb(yield* ObjectStorage.use((storage) => storage.serve({ key, mime: media.mime }, media.options)).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request(`https://storage.test/${key}`, init)))));
    return { status: response.status, headers: response.headers, body: yield* Effect.promise(() => response.bytes()) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(R2.layer({ bucket: env.BUCKET, name: 'objects' }), { excludeTestServices: true })('object storage over an R2 binding', (it) => {
    it.effect(
        'passes the method, range, and precondition of a request to the store, and sets the caller headers',
        Effect.fnUntraced(function* () {
            const key = 'media/served';
            const size = content.length;
            const { httpEtag } = yield* Effect.promise(() => env.BUCKET.put(key, content, { httpMetadata: { contentType: media.mime } })).pipe(Effect.flatMap(Effect.fromNullishOr));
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
        'stores a sized object with metadata, checks write conditions and reads a byte range',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'sized/object';
            const created = yield* storage.put(key, content, { contentType: media.mime, metadata: { title: 'clip' }, ifNoneMatch: '*' });
            const etag = yield* Effect.fromNullishOr(created.etag);
            assert.strictEqual(ByteSize.toNumberUnsafe(created.size), 61);
            assert.strictEqual(created.contentType, media.mime);
            assert.deepStrictEqual(created.metadata, { title: 'clip' });
            const duplicate = yield* Effect.flip(storage.put(key, 'duplicate', { ifNoneMatch: '*' }));
            assert.strictEqual(duplicate.reason._tag, 'PreconditionFailed', 'create-only put');
            const mismatch = yield* Effect.flip(storage.get(key, { ifMatch: '"mismatch"' }));
            assert.strictEqual(mismatch.reason._tag, 'PreconditionFailed', 'read with a different entity tag');
            const held = yield* storage.head(key).pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(held.etag, etag);
            assert.deepStrictEqual(held.metadata, { title: 'clip' });
            const ranged = yield* storage.get(key, { range: { start: 3, end: 9 }, ifMatch: etag });
            assert.strictEqual(ByteSize.toNumberUnsafe(ranged.info.size), 7);
            assert.deepStrictEqual(yield* ranged.bytes, content.slice(3, 10));
            yield* storage.put(key, 'new', { ifMatch: etag });
            assert.strictEqual(new TextDecoder().decode(yield* storage.get(key).pipe(Effect.flatMap(({ bytes }) => bytes))), 'new');
        }),
    );

    it.effect(
        'streams an unsized object across multipart boundaries without dropping or duplicating bytes',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'stream/multipart';
            const segment = 3 * 1024 * 1024;
            const result = yield* storage.put(key, Stream.make(new Uint8Array(segment).fill(21), new Uint8Array(segment).fill(73), new Uint8Array(113).fill(122)));
            const size = segment * 2 + 113;
            assert.strictEqual(ByteSize.toNumberUnsafe(result.size), size);
            const actual = yield* storage.get(key).pipe(Effect.flatMap(({ bytes }) => bytes));
            assert.strictEqual(actual.byteLength, size);
            assert.isTrue(actual.subarray(0, segment).every((byte) => byte === 21));
            assert.isTrue(actual.subarray(segment, segment * 2).every((byte) => byte === 73));
            assert.isTrue(actual.subarray(segment * 2).every((byte) => byte === 122));
        }),
    );

    it.effect.each([0, 5 * 1024 * 1024])(
        'stores a stream of exactly %i bytes when no residual multipart bytes remain',
        Effect.fnUntraced(function* (size) {
            const storage = yield* ObjectStorage;
            const key = `stream/sized-${size}`;
            const written = yield* storage.put(key, Stream.make(new Uint8Array(size).fill(42)));
            assert.strictEqual(ByteSize.toNumberUnsafe(written.size), size);
            const actual = yield* storage.get(key).pipe(Effect.flatMap(({ bytes }) => bytes));
            assert.strictEqual(actual.byteLength, size);
            assert.isTrue(actual.every((byte) => byte === 42));
        }),
    );

    it.effect(
        'rejects conditional writes to an unsized stream without changing the existing object',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'stream/conditional';
            const created = yield* storage.put(key, 'held');
            const etag = yield* Effect.fromNullishOr(created.etag);
            const replacement = Stream.make(new TextEncoder().encode('replace'));
            const conflict = yield* Effect.flip(storage.put(key, replacement, { ifNoneMatch: '*' }));
            const match = yield* Effect.flip(storage.put(key, replacement, { ifMatch: etag }));
            assert.strictEqual(conflict.reason._tag, 'Unsupported');
            assert.strictEqual(match.reason._tag, 'Unsupported');
            assert.strictEqual(new TextDecoder().decode(yield* storage.get(key).pipe(Effect.flatMap(({ bytes }) => bytes))), 'held');
        }),
    );

    it.effect(
        'copies an object, lists delimiter groups and deletes selected objects without affecting other keys',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'catalog/source.txt';
            yield* storage.put(key, 'original', { contentType: 'text/plain', metadata: { label: 'held' } });
            yield* storage.put('catalog/sub/leaf.txt', 'remaining');
            const copied = yield* storage.copy(key, 'catalog/copy.txt');
            assert.strictEqual(copied.contentType, 'text/plain');
            assert.deepStrictEqual(copied.metadata, { label: 'held' });
            const listed = yield* Stream.runCollect(storage.list({ prefix: 'catalog/', delimiter: '/' }));
            assert.deepStrictEqual(listed.map((entry) => (Predicate.isString(entry) ? entry : entry.key)).toSorted(), ['catalog/copy.txt', 'catalog/source.txt', 'catalog/sub/']);
            assert.strictEqual(new TextDecoder().decode(yield* storage.get('catalog/copy.txt').pipe(Effect.flatMap(({ bytes }) => bytes))), 'original');
            yield* storage.deleteMany([key, 'catalog/copy.txt', 'catalog/missing.txt']);
            yield* storage.delete(key);
            const remaining = yield* Stream.runCollect(storage.list({ prefix: 'catalog/' }));
            assert.deepStrictEqual(
                remaining.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                ['catalog/sub/leaf.txt'],
            );
        }),
    );

    it.effect(
        'aborts a pending multipart upload so it cannot subsequently be completed',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'stream/abandoned';
            const upload = yield* Effect.promise(() => env.BUCKET.createMultipartUpload(key));
            const part = yield* Effect.promise(() => upload.uploadPart(1, content));
            yield* storage.abortUpload(key, upload.uploadId);
            yield* Effect.promise(() => expect(upload.complete([part])).rejects.toThrow('The specified multipart upload does not exist.'));

            assert.deepStrictEqual(yield* storage.head(key), Option.none());
        }),
    );
});
