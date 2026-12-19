import { assert, type Vitest } from '@effect/vitest';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Bytes, ByteSize, Effect, Option, Predicate, Stream } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (key: string, options?: Parameters<ObjectStorage['Service']['get']>[1]) =>
    ObjectStorage.use(({ get }) => get(key, options)).pipe(
        Effect.flatMap(({ bytes }) => bytes),
        Effect.map((body) => new TextDecoder().decode(body)),
    );
const list = (options: Parameters<ObjectStorage['Service']['list']>[0]) =>
    ObjectStorage.use((storage) =>
        storage.list(options).pipe(
            Stream.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
            Stream.runCollect,
        ),
    );
const serve = (key: string, init: RequestInit = {}) =>
    ObjectStorage.use((storage) => storage.serve({ key })).pipe(
        Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request(`https://storage.test/${key}`, init))),
        Effect.map((response) => HttpServerResponse.toWeb(response)),
        Effect.flatMap((response) =>
            Effect.map(
                Effect.promise(() => response.text()),
                (body) => ({ status: response.status, length: response.headers.get('content-length'), range: response.headers.get('content-range'), etag: response.headers.get('etag'), body }),
            ),
        ),
    );

// --- [TESTS] ---------------------------------------------------------------------------

const storageCases = (it: Vitest.MethodsNonLive<ObjectStorage>, { metadata = true, conditionalCopy = true, declaredType = true }: { readonly metadata?: boolean; readonly conditionalCopy?: boolean; readonly declaredType?: boolean } = {}) => {
    it.effect(
        'reports the byte length of a multibyte object consistently on put, head, and get',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'described/clip.mp4';
            const contentType = 'video/mp4';
            const expected = Uint8Array.of(0xe9, 0x9f, 0xb3, 0, 0xf0, 0x9f, 0x8e, 0x9e);
            const stored = yield* storage.put(key, '音\0🎞', { contentType });
            const held = yield* storage.head(key).pipe(Effect.flatMap(Effect.fromOption));
            const { info, bytes } = yield* storage.get(key);
            const etag = yield* Effect.fromNullishOr(stored.etag);
            const observed = [stored, held, info].map((entry) => ({ key: entry.key, size: entry.size, etag: entry.etag, contentType: declaredType ? entry.contentType : undefined }));
            assert.deepStrictEqual({ observed, bytes: yield* bytes }, { observed: Array.replicate({ key, size: ByteSize.bytes(expected.byteLength), etag, contentType: declaredType ? contentType : undefined }, 3), bytes: expected });
        }),
    );

    it.effect(
        'reports the metadata the provider stores on the original, copy and replacement',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const original = { contentType: 'video/mp4', metadata: { title: 'first' } };
            const replacement = { contentType: 'video/webm', metadata: { title: 'second' } };
            yield* storage.put('tagged/source', 'clip', original);
            const copied = yield* storage.copy('tagged/source', 'tagged/copy');
            const replaced = yield* storage.copy('tagged/source', 'tagged/replaced', replacement);
            const held = yield* storage.head('tagged/source').pipe(Effect.flatMap(Effect.fromOption));
            assert.deepStrictEqual(
                [held, copied, replaced].map((entry) => ({ contentType: declaredType ? entry.contentType : undefined, metadata: entry.metadata })),
                [original, original, replacement].map((entry) => ({ contentType: declaredType && metadata ? entry.contentType : undefined, metadata: metadata ? entry.metadata : undefined })),
            );
        }),
    );

    it.effect(
        'tells an absent object from an empty one',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('empty', '');
            const error = yield* Effect.flip(storage.get('absent'));
            assert.deepStrictEqual({ empty: yield* read('empty'), absent: yield* storage.head('absent'), failure: [error.operation, error.reason._tag] }, { empty: '', absent: Option.none(), failure: ['get', 'NotFound'] });
        }),
    );

    it.effect(
        'stores a stream of unstated size larger than one multipart part',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const chunks = [new Uint8Array(3 * 1024 * 1024).fill(21), new Uint8Array(3 * 1024 * 1024).fill(73), new Uint8Array(113).fill(122)];
            const expected = Bytes.concat(chunks);
            const { size } = yield* storage.put('streamed', Stream.fromIterable(chunks));
            const stored = yield* Effect.flatMap(storage.get('streamed'), ({ bytes }) => bytes);
            assert.deepStrictEqual([ByteSize.toNumberUnsafe(size), stored.byteLength], [expected.byteLength, expected.byteLength]);
            assert.strictEqual(
                stored.findIndex((byte, index) => byte !== expected[index]),
                -1,
                'offset of the first differing byte',
            );
        }),
    );

    it.effect(
        'keeps the stored object when the stream replacing it fails',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('kept', 'original');
            const cut = Stream.make(new TextEncoder().encode('repl')).pipe(Stream.concat(Stream.fail(ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', 'kept')())));
            const error = yield* Effect.flip(storage.put('kept', cut));
            assert.deepStrictEqual([error.operation, error.reason._tag, yield* read('kept')], ['put', 'Unavailable', 'original']);
        }),
    );

    it.effect(
        'lets one of several concurrent create-only writes through',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const bodies = ['a', 'b', 'c', 'd', 'e', 'f'];
            const [accepted, refused] = yield* Effect.partition(bodies, (body) => Effect.as(storage.put('created', body, { ifNoneMatch: '*' }), body), { concurrency: 'unbounded' });
            assert.deepStrictEqual(
                refused.map(({ reason }) => reason._tag),
                bodies.slice(1).map(() => 'PreconditionFailed'),
            );
            assert.deepStrictEqual(accepted, [yield* read('created')]);
        }),
    );

    it.effect(
        'reads and replaces an object only under its current ETag',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const current = yield* Effect.fromNullishOr((yield* storage.put('versioned', 'first')).etag);
            const stale = yield* Effect.fromNullishOr((yield* storage.put('versioned-other', 'other')).etag);
            const refused = yield* Effect.all([Effect.flip(storage.get('versioned', { ifMatch: stale })), Effect.flip(storage.put('versioned', 'lost', { ifMatch: stale }))]);
            assert.deepStrictEqual(
                refused.map(({ reason, operation }) => [operation, reason._tag]),
                [
                    ['get', 'PreconditionFailed'],
                    ['put', 'PreconditionFailed'],
                ],
            );
            assert.strictEqual(yield* read('versioned', { ifMatch: current }), 'first');
            yield* storage.put('versioned', 'second', { ifMatch: current });
            assert.strictEqual(yield* read('versioned'), 'second');
        }),
    );

    it.effect.each([
        { name: 'both bounds included', range: { start: 2, end: 4 }, expected: 'cde' },
        { name: 'the last byte alone', range: { start: 9, end: 9 }, expected: 'j' },
        { name: 'an end past the object cut to its size', range: { start: 7, end: 999 }, expected: 'hij' },
        { name: 'no end through the last byte', range: { start: 8 }, expected: 'ij' },
    ])(
        'reads a range with $name',
        Effect.fnUntraced(function* ({ range, expected }) {
            const storage = yield* ObjectStorage;
            yield* storage.put('ranged', 'abcdefghij');
            const { info, bytes } = yield* storage.get('ranged', { range });
            assert.strictEqual(new TextDecoder().decode(yield* bytes), expected);
            assert.strictEqual(ByteSize.toNumberUnsafe(info.size), expected.length);
        }),
    );

    it.effect.each([
        { name: 'starts at the first unavailable byte', range: { start: 10 } },
        { name: 'ends one byte before it starts', range: { start: 5, end: 4 } },
    ])(
        'refuses a range that $name',
        Effect.fnUntraced(function* ({ range }) {
            const storage = yield* ObjectStorage;
            const key = 'ranged';
            yield* storage.put(key, 'abcdefghij');
            const error = yield* Effect.flip(storage.get(key, { range }));
            assert.deepStrictEqual([error.operation, error.key, error.reason._tag], ['get', Option.some(key), 'RangeNotSatisfiable']);
        }),
    );

    it.effect(
        'copies an object apart from its source, and refuses an absent source',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('copied/source', 'first');
            yield* storage.copy('copied/source', 'copied/target');
            yield* storage.put('copied/source', 'second');
            const error = yield* Effect.flip(storage.copy('copied/absent', 'copied/never'));
            assert.deepStrictEqual([error.operation, error.reason._tag], ['copy', 'NotFound']);
            assert.deepStrictEqual([yield* read('copied/target'), yield* list({ prefix: 'copied/' })], ['first', ['copied/source', 'copied/target']]);
        }),
    );

    it.effect(
        conditionalCopy ? 'refuses a create-only copy over an existing object' : 'replaces an existing object on an unconditional copy',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('occupied/source', 'source');
            yield* storage.put('occupied/target', 'target');
            yield* conditionalCopy
                ? storage.copy('occupied/source', 'occupied/target', { ifNoneMatch: '*' }).pipe(
                      Effect.flip,
                      Effect.map((error) => assert.strictEqual(error.reason._tag, 'PreconditionFailed')),
                  )
                : storage.copy('occupied/source', 'occupied/target');
            assert.strictEqual(yield* read('occupied/target'), conditionalCopy ? 'target' : 'source');
        }),
    );

    it.effect(
        'stores, copies, lists, and deletes a key of characters URLs reserve',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = "reserved/a!b'c(d)e*f g+h%25i&j=k#l?m.txt";
            const target = 'reserved/ü+%2F.txt';
            yield* storage.put(key, 'reserved');
            yield* storage.copy(key, target);
            assert.deepStrictEqual([yield* read(key), yield* read(target), yield* list({ prefix: 'reserved/' })], ['reserved', 'reserved', [key, target]]);
            yield* storage.deleteMany([key, target]);
            assert.deepStrictEqual(yield* list({ prefix: 'reserved/' }), []);
        }),
    );

    it.effect(
        'lists keys under a prefix in order, groups them at a delimiter, and stops at a limit',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['listed/b', 'listed/sub/c', 'listed/a', 'listed-beside', 'listed/sub/d'], (key) => storage.put(key, key), { discard: true });
            assert.deepStrictEqual(yield* list({ prefix: 'listed/' }), ['listed/a', 'listed/b', 'listed/sub/c', 'listed/sub/d']);
            assert.sameMembers([...(yield* list({ prefix: 'listed/', delimiter: '/' }))], ['listed/a', 'listed/b', 'listed/sub/']);
            assert.deepStrictEqual(yield* list({ prefix: 'listed/', limit: 3 }), ['listed/a', 'listed/b', 'listed/sub/c']);
        }),
    );

    it.effect(
        'lists and deletes more objects than one request carries',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const options = { prefix: 'bulk/' };
            const keys = Array.makeBy(1002, (index) => `${options.prefix}${String(index).padStart(4, '0')}`);
            yield* Effect.forEach(keys, (key) => storage.put(key, key), { concurrency: 32, discard: true });
            assert.deepStrictEqual(yield* list(options), keys);
            yield* storage.deleteMany(keys.slice(1));
            assert.deepStrictEqual(yield* list(options), keys.slice(0, 1));
        }),
    );

    it.effect(
        'deletes the keys it is given, absent ones included, and no others',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['dropped/a', 'dropped/b', 'dropped/kept'], (key) => storage.put(key, key), { discard: true });
            yield* storage.deleteMany(['dropped/a', 'dropped/absent']);
            yield* storage.delete('dropped/b');
            yield* storage.delete('dropped/b');
            assert.deepStrictEqual(yield* list({ prefix: 'dropped/' }), ['dropped/kept']);
        }),
    );

    it.effect.each([
        { name: 'a GET with the whole object', key: 'served.txt', init: {}, expected: { status: 200, length: '11', range: null, body: 'hello world' } },
        { name: 'a HEAD with its headers alone', key: 'served.txt', init: { method: 'HEAD' }, expected: { status: 200, length: '11', range: null, body: '' } },
        { name: 'a range with those bytes', key: 'served.txt', init: { headers: { range: 'bytes=6-10' } }, expected: { status: 206, length: '5', range: 'bytes 6-10/11', body: 'world' } },
        { name: 'a range past its end with its size', key: 'served.txt', init: { headers: { range: 'bytes=11-' } }, expected: { status: 416, range: 'bytes */11' } },
        { name: 'an absent key with 404', key: 'absent.txt', init: {}, expected: { status: 404 } },
    ])(
        'answers $name',
        Effect.fnUntraced(function* ({ key, init, expected }) {
            yield* ObjectStorage.use((storage) => storage.put('served.txt', 'hello world'));
            assert.deepInclude(yield* serve(key, init), expected);
        }),
    );

    it.effect(
        'answers 304 to a request naming the ETag it served',
        Effect.fnUntraced(function* () {
            yield* ObjectStorage.use((storage) => storage.put('revalidated.txt', 'hello world'));
            const etag = yield* Effect.fromNullishOr((yield* serve('revalidated.txt')).etag);
            assert.deepInclude(yield* serve('revalidated.txt', { headers: { 'if-none-match': etag } }), { status: 304, etag, body: '' });
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { storageCases };
