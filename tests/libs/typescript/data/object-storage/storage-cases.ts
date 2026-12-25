import { assert, type Vitest } from '@effect/vitest';
import { ObjectInfo } from '@rasm/object-storage/object-info';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Bytes, ByteSize, Effect, Option, Stream, Struct } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (key: string, options?: Parameters<ObjectStorage['Service']['get']>[1]) =>
    ObjectStorage.use(({ get }) => get(key, options)).pipe(
        Effect.flatMap(({ bytes }) => bytes),
        Effect.map((body) => new TextDecoder().decode(body)),
    );
const list = (options: Parameters<ObjectStorage['Service']['list']>[0]) => ObjectStorage.use((storage) => storage.list(options).pipe(Stream.map(Struct.get('key')), Stream.runCollect));
const folder = (options: Parameters<ObjectStorage['Service']['folder']>[0]) => ObjectStorage.use((storage) => Stream.runCollect(storage.folder(options))).pipe(Effect.map((entries) => entries.map(ObjectStorage.Entry.match({ Folder: ({ prefix }) => ({ prefix }), Object: ({ info }) => ({ key: info.key }) }))));
const serve = (key: string, init: RequestInit = {}) =>
    ObjectStorage.use((storage) => storage.serve({ key, mime: 'text/plain' })).pipe(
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

const storageCases = (
    it: Vitest.MethodsNonLive<ObjectStorage>,
    { attributes = Struct.keys(ObjectInfo.Attributes.fields), conditionalCopy = true, deleteLimit = 1 }: { readonly attributes?: readonly (keyof typeof ObjectInfo.Attributes.fields)[]; readonly conditionalCopy?: boolean; readonly deleteLimit?: number } = {},
) => {
    it.effect(
        'reports the byte length of a multibyte object consistently on put, head, get, and list',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'described/clip.mp4';
            const expected = Uint8Array.of(0xe9, 0x9f, 0xb3, 0, 0xf0, 0x9f, 0x8e, 0x9e);
            const stored = yield* storage.put(key, '音\0🎞', { contentType: 'video/mp4' });
            const held = yield* storage.head(key).pipe(Effect.flatMap(Effect.fromOption));
            const { info, bytes } = yield* storage.get(key);
            const listed = yield* Stream.runCollect(storage.list({ prefix: key }));
            const etag = yield* Effect.fromNullishOr(stored.etag);
            assert.deepStrictEqual(
                [stored, held, info, ...listed].map((entry) => ({ key: entry.key, size: entry.size, etag: entry.etag })),
                Array.replicate({ key, size: ByteSize.bytes(expected.byteLength), etag }, 4),
            );
            assert.deepStrictEqual(yield* bytes, expected);
        }),
    );

    it.effect(
        'keeps every attribute of an object on its copy, replacing those a copy names',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const original = { contentType: 'video/mp4', contentEncoding: 'gzip', contentLanguage: 'de', contentDisposition: 'inline', cacheControl: 'max-age=60', metadata: { title: 'first' } };
            const replacement = { contentLanguage: 'fa', metadata: { title: 'second' } };
            yield* storage.put('tagged/source', 'clip', original);
            const copied = yield* storage.copy('tagged/source', 'tagged/copy');
            const replaced = yield* storage.copy('tagged/source', 'tagged/replaced', replacement);
            const held = yield* storage.head('tagged/source').pipe(Effect.flatMap(Effect.fromOption));
            assert.deepStrictEqual(
                [held, copied, replaced].map((entry) => Struct.pick(entry, attributes)),
                [original, original, { ...original, ...replacement }].map((entry) => Struct.pick(entry, attributes)),
            );
        }),
    );

    it.effect(
        'tells an absent object from an empty one',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('empty', '');
            const error = yield* Effect.flip(storage.get('absent'));
            assert.deepStrictEqual({ empty: yield* read('empty'), absent: yield* storage.head('absent'), failure: [error.subject, error.reason._tag] }, { empty: '', absent: Option.none(), failure: ['get', 'NotFound'] });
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
        'keeps the stored object when the stream replacing it fails, and fails as that stream does',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('kept', 'original');
            const cut = Stream.make(new TextEncoder().encode('repl')).pipe(Stream.concat(Stream.fail('cut' as const)));
            assert.deepStrictEqual([yield* Effect.flip(storage.put('kept', cut)), yield* read('kept')], ['cut', 'original']);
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
                refused.map(({ reason, subject }) => [subject, reason._tag]),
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
        { name: 'both bounds included', range: { start: 2, end: 4 }, served: { start: 2, end: 4 }, expected: 'cde' },
        { name: 'the last byte alone', range: { start: 9, end: 9 }, served: { start: 9, end: 9 }, expected: 'j' },
        { name: 'an end past the object cut to its size', range: { start: 7, end: 999 }, served: { start: 7, end: 9 }, expected: 'hij' },
        { name: 'no end through the last byte', range: { start: 8 }, served: { start: 8, end: 9 }, expected: 'ij' },
    ])(
        'reads a range with $name, beside the size of the whole object',
        Effect.fnUntraced(function* ({ range, served, expected }) {
            const storage = yield* ObjectStorage;
            yield* storage.put('ranged', 'abcdefghij');
            const held = yield* storage.get('ranged', { range });
            assert.deepStrictEqual([new TextDecoder().decode(yield* held.bytes), held.range, ByteSize.toNumberUnsafe(held.info.size)], [expected, served, 10]);
        }),
    );

    it.effect.each([
        { name: 'starts at the first unavailable byte', body: 'abcdefghij', range: { start: 10 } },
        { name: 'ends one byte before it starts', body: 'abcdefghij', range: { start: 5, end: 4 } },
        { name: 'asks an empty object for its first byte', body: '', range: { start: 0 } },
    ])(
        'refuses a range that $name',
        Effect.fnUntraced(function* ({ body, range }) {
            const storage = yield* ObjectStorage;
            const key = 'ranged';
            yield* storage.put(key, body);
            const error = yield* Effect.flip(storage.get(key, { range }));
            assert.deepStrictEqual([error.subject, error.key, error.reason._tag], ['get', key, 'RangeNotSatisfiable']);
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
            assert.deepStrictEqual([error.subject, error.key, error.reason._tag], ['copy', 'copied/absent', 'NotFound']);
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
            yield* storage.delete([key, target]);
            assert.deepStrictEqual(yield* list({ prefix: 'reserved/' }), []);
        }),
    );

    it.effect.each(['dots/a/../b', 'dots/./b'])(
        'refuses key %s or holds it apart from the object a URL resolves it to',
        Effect.fnUntraced(function* (key) {
            const storage = yield* ObjectStorage;
            yield* storage.put('dots/b', 'other');
            const refusal = yield* storage.put(key, 'held').pipe(Effect.flip, Effect.option);
            const copied = yield* Effect.option(storage.copy(key, 'dots/copied'));
            const found = yield* Effect.option(read(key));
            yield* Effect.ignore(storage.copy('dots/b', key));
            yield* Effect.ignore(storage.delete(key));
            assert.strictEqual(yield* read('dots/b'), 'other');
            assert.deepStrictEqual([Option.map(refusal, ({ reason }) => reason._tag), found, Option.isSome(copied)], Option.isSome(refusal) ? [Option.some('InvalidKey'), Option.none(), false] : [Option.none(), Option.some('held'), true]);
        }),
    );

    it.effect(
        'lists the objects under a prefix in order up to a limit, and one level of them as objects and folders',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['listed/b', 'listed/sub/c', 'listed/a', 'listed-beside', 'listed/sub/d'], (key) => storage.put(key, key), { discard: true });
            assert.deepStrictEqual(yield* list({ prefix: 'listed/' }), ['listed/a', 'listed/b', 'listed/sub/c', 'listed/sub/d']);
            assert.sameDeepMembers([...(yield* folder({ prefix: 'listed/' }))], [{ key: 'listed/a' }, { key: 'listed/b' }, { prefix: 'listed/sub/' }]);
            assert.sameDeepMembers([...(yield* folder({ prefix: 'listed', delimiter: '-' }))], [{ key: 'listed/a' }, { key: 'listed/b' }, { key: 'listed/sub/c' }, { key: 'listed/sub/d' }, { prefix: 'listed-' }]);
            assert.deepStrictEqual(yield* list({ prefix: 'listed/', limit: 3 }), ['listed/a', 'listed/b', 'listed/sub/c']);
        }),
    );

    it.effect(
        'lists every page of a prefix and of a folder',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const keys = ['paged/a/1', 'paged/a/2', 'paged/b', 'paged/c', 'paged/d'];
            yield* Effect.forEach(keys, (key) => storage.put(key, key), { concurrency: keys.length, discard: true });
            assert.deepStrictEqual(yield* list({ prefix: 'paged/', pageSize: 2 }), keys);
            assert.sameDeepMembers([...(yield* folder({ prefix: 'paged/', pageSize: 1 }))], [{ prefix: 'paged/a/' }, { key: 'paged/b' }, { key: 'paged/c' }, { key: 'paged/d' }]);
        }),
    );

    it.effect(
        'deletes more keys than one request carries',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const keys = Array.makeBy(deleteLimit + 1, (index) => `bulk/${index}`);
            const held = [`bulk/0`, `bulk/${deleteLimit}`];
            yield* Effect.forEach(held, (key) => storage.put(key, key), { discard: true });
            yield* storage.delete(keys);
            assert.deepStrictEqual(yield* list({ prefix: 'bulk/' }), []);
        }),
    );

    it.effect(
        'deletes the keys it is given, absent ones included, and no others',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['dropped/a', 'dropped/b', 'dropped/kept'], (key) => storage.put(key, key), { discard: true });
            yield* storage.delete(['dropped/a', 'dropped/absent']);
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
