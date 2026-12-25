import { assert, type Vitest } from '@effect/vitest';
import { ObjectInfo } from '@rasm/object-storage/object-info';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Arbitrary, Array, Bytes, ByteSize, Effect, Option, Record, Result, Schema, Stream, Struct } from 'effect';
import { Digest, SecureRandom } from 'effect/crypto';
import { Hex } from 'effect/encoding';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const PART = ByteSize.toNumberUnsafe(ByteSize.mebibytes(5));
const ABSENT = '"absent"';

// --- [TYPES] ---------------------------------------------------------------------------

const Step = Schema.TaggedUnion({
    Put: { key: Schema.Natural, writers: Schema.Literals([1, 2, 3]), condition: Schema.Literals(['None', 'Create', 'Current', 'Superseded']) },
    Copy: { source: Schema.Natural, target: Schema.Natural, create: Schema.Boolean },
    Delete: { keys: Schema.Array(Schema.Natural).check(Schema.isMaxLength(3)) },
    Upload: { key: Schema.Natural, resumed: Schema.Boolean, completion: Schema.Literals(['Answered', 'Repeated', 'Refused']) },
});

interface Held {
    readonly digest: string;
    readonly etag?: string | undefined;
    readonly superseded?: string | undefined;
}

interface Provided<R> {
    readonly attributes?: readonly (keyof typeof ObjectInfo.Attributes.fields)[];
    readonly conditionalCopy?: boolean;
    readonly deleteLimit?: number;
    readonly refused: readonly string[];
    readonly apart?: readonly string[];
    readonly runs?: number;
    readonly observe: (prefix: string) => Effect.Effect<Record.ReadonlyRecord<string, { readonly body: Uint8Array; readonly etag?: string | undefined }>, never, ObjectStorage | R>;
    readonly upload?: (key: string, file: Blob, options: Omit<typeof Step.cases.Upload.Type, '_tag' | 'key'>) => Effect.Effect<boolean, never, ObjectStorage | R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const digestOf = (body: Uint8Array) => Digest.Digest.use((digester) => digester.digest(Digest.sha256, body)).pipe(Effect.map(Hex.encode), Effect.provide(Digest.layerWebCrypto));

const read = (key: string, options?: Parameters<ObjectStorage['Service']['get']>[1]) =>
    ObjectStorage.use(({ get }) => get(key, options)).pipe(
        Effect.flatMap(({ bytes }) => bytes),
        Effect.map((body) => new TextDecoder().decode(body)),
    );
const list = (options: Parameters<ObjectStorage['Service']['list']>[0]) => ObjectStorage.use((storage) => storage.list(options).pipe(Stream.map(Struct.get('key')), Stream.runCollect));
const listFolder = (options: Parameters<ObjectStorage['Service']['listFolder']>[0]) =>
    ObjectStorage.use((storage) => Stream.runCollect(storage.listFolder(options))).pipe(Effect.map((entries) => entries.map(ObjectStorage.Entry.match({ Folder: ({ prefix }) => ({ prefix }), Object: ({ info }) => ({ key: info.key }) }))));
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

const take = <R>({ prefix, keys, observe, upload, conditionalCopy = true }: Provided<R> & { readonly prefix: string; readonly keys: readonly string[] }) => {
    const keyAt = (at: number) => keys[at % keys.length] ?? '';
    const found = observe(prefix).pipe(Effect.flatMap((objects) => Effect.all(Record.map(objects, ({ body, etag }) => Effect.map(digestOf(body), (digest) => ({ digest, etag }))))));
    return Effect.fnUntraced(function* (model: Record.ReadonlyRecord<string, Held>, step: typeof Step.Type, index: number) {
        const storage = yield* ObjectStorage;
        const next = yield* Step.match(step, {
            Put: Effect.fnUntraced(function* ({ key: at, writers, condition }) {
                const key = keyAt(at);
                const { [key]: before } = model;
                const { options, expected } = {
                    None: { options: {}, expected: writers },
                    Create: { options: { ifNoneMatch: '*' as const }, expected: before === undefined ? 1 : 0 },
                    Current: { options: { ifMatch: before?.etag ?? ABSENT }, expected: before === undefined ? 0 : 1 },
                    Superseded: { options: { ifMatch: before?.superseded ?? ABSENT }, expected: before !== undefined && before.superseded === before.etag ? 1 : 0 },
                }[condition];
                const bodies = Array.makeBy(writers, (writer) => new TextEncoder().encode(`body ${index}.${writer}`));
                const [stored, refused] = yield* Effect.partition(bodies, (body) => Effect.zipWith(storage.put(key, body, options), digestOf(body), ({ etag }, digest) => ({ digest, etag })), { concurrency: 'unbounded' });
                assert.deepStrictEqual([stored.length, Array.dedupe(refused.map(({ reason }) => reason._tag))], [expected, expected === writers ? [] : ['PreconditionFailed']], `writers of ${key} let through, and why the others were not`);
                assert.lengthOf(Array.dedupe(stored.map(Struct.get('etag'))), stored.length, `ETags answered to ${stored.length} writers of ${key}`);
                const { [key]: held } = yield* found;
                const last = Option.orElse(
                    Array.findFirst(stored, ({ digest }) => digest === held?.digest),
                    () => Array.head(stored),
                );
                return Option.match(last, { onNone: () => model, onSome: (written) => ({ ...model, [key]: { ...written, superseded: before?.etag } }) });
            }),
            Copy: Effect.fnUntraced(function* ({ source, target, create }) {
                const from = keyAt(source);
                const to = keyAt(target);
                const { [from]: copied, [to]: before } = model;
                const creating = create && conditionalCopy;
                const answer = yield* Effect.result(storage.copy(from, to, { contentType: 'text/csv', ...(creating && { ifNoneMatch: '*' }) }));
                const expected = creating && before !== undefined ? 'PreconditionFailed' : undefined;
                assert.strictEqual(Option.getOrUndefined(Result.getFailure(answer))?.reason._tag, copied === undefined ? 'NotFound' : expected, `copy of ${from} to ${to}`);
                return Result.match(answer, { onFailure: () => model, onSuccess: ({ etag }) => ({ ...model, [to]: { digest: copied?.digest ?? '', etag, superseded: before?.etag } }) });
            }),
            Delete: ({ keys: at }) => {
                const gone = new Set(at.map(keyAt));
                return Effect.as(
                    storage.delete([...gone]),
                    Record.filter(model, (_, key) => !gone.has(key)),
                );
            },
            Upload:
                upload === undefined
                    ? () => Effect.succeed(model)
                    : Effect.fnUntraced(function* ({ key: at, completion, resumed }) {
                          const key = keyAt(at);
                          const file = Bytes.concat([new Uint8Array(PART), Uint8Array.of(index)]);
                          const stored = yield* upload(key, new Blob([file]), { completion, resumed });
                          assert.strictEqual(stored, model[key] === undefined && completion !== 'Refused', `upload to ${key} went through`);
                          return stored ? { ...model, [key]: { digest: yield* digestOf(file), etag: (yield* found)[key]?.etag } } : model;
                      }),
        });
        const held = yield* found;
        const stated = Record.map(next, ({ digest, etag }, key) => ({ digest, etag: held[key]?.etag === undefined ? undefined : etag }));
        assert.deepStrictEqual(held, stated, `objects a second client finds after step ${index}, ${step._tag}`);
        return next;
    });
};

// --- [TESTS] ---------------------------------------------------------------------------

const storageCases = <R = never>(it: Vitest.MethodsNonLive<ObjectStorage | R>, provided: Provided<R>) => {
    const { attributes = Struct.keys(ObjectInfo.Attributes.fields), conditionalCopy = true, deleteLimit = 1, apart = [], runs = 25 } = provided;

    it.effect.prop(
        'holds for a second client what a plain record holds, after any writes, copies, removals and uploads',
        { steps: Arbitrary.array(Arbitrary.schema(Step), { minLength: 1, maxLength: 8 }) },
        Effect.fnUntraced(function* ({ steps }) {
            const prefix = `${SecureRandom.uuidV7Unsafe()}/`;
            const keys = ['a', 'b/c', "b/d e+%2F!'()*.txt", ...apart].map((key) => `${prefix}${key}`);
            yield* Effect.reduce(steps, () => Record.empty<string, Held>(), take({ ...provided, prefix, keys }));
        }),
        { arbitrary: { runs } },
    );

    it.effect.each(provided.refused.map((key) => ({ key })))(
        'refuses key $key in every operation, and does nothing of what it was asked with it',
        Effect.fnUntraced(function* ({ key }) {
            const storage = yield* ObjectStorage;
            yield* storage.put('refused/held', 'held');
            yield* Effect.forEach(
                [storage.sign(PresignedUrl.Request.cases.DeleteObject.make({ key })), storage.abortUpload(key, 'upload'), storage.head(key), storage.get(key), storage.put(key, 'replacement'), storage.copy('refused/held', key), storage.copy(key, 'refused/copied'), storage.delete(['refused/held', key])],
                (attempt) =>
                    attempt.pipe(
                        Effect.asVoid,
                        Effect.flip,
                        Effect.map((error) => assert.deepStrictEqual([error.reason._tag, error.key], ['InvalidKey', key], error.subject)),
                    ),
                { discard: true },
            );
            assert.deepStrictEqual([yield* read('refused/held'), yield* storage.head('refused/copied')], ['held', Option.none()]);
        }),
    );

    it.effect.each(['signed/a/../other.txt', 'signed/../../elsewhere/x', '..'])(
        'refuses to sign key %s, which a URL resolves to another object',
        Effect.fnUntraced(function* (key) {
            const error = yield* ObjectStorage.use((storage) => Effect.flip(storage.sign(PresignedUrl.Request.cases.GetObject.make({ key }))));
            assert.deepStrictEqual([error.reason._tag, error.key], ['InvalidKey', key]);
        }),
    );

    it.effect(
        'describes an object alike when it stores, looks up, lists and reads it, whole and in part',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const key = 'described/clip.mp4';
            const body = yield* Effect.promise(() => new Response(new Blob(['音\0🎞']).stream().pipeThrough(new CompressionStream('gzip'))).arrayBuffer()).pipe(Effect.map((bytes) => new Uint8Array(bytes)));
            const original = { contentType: 'video/mp4', contentEncoding: 'gzip', contentLanguage: 'de', contentDisposition: 'inline', cacheControl: 'max-age=60', metadata: { title: 'first' } };
            const stored = yield* storage.put(key, body, original);
            const held = yield* storage.head(key).pipe(Effect.flatMap(Effect.fromOption));
            const [listed] = yield* Stream.runCollect(storage.list({ prefix: key }));
            const whole = yield* storage.get(key);
            const part = yield* storage.get(key, { range: { start: 2, end: 5 } });
            assert.deepStrictEqual([yield* whole.bytes, yield* part.bytes, ByteSize.toNumberUnsafe(held.size)], [body, body.slice(2, 6), body.byteLength]);
            assert.deepStrictEqual(Struct.pick(held, attributes), Struct.pick(original, attributes));
            assert.deepStrictEqual(Struct.pick(held, Struct.keys(stored)), stored);
            assert.deepStrictEqual(Struct.pick(listed ?? held, ['key', 'size', 'etag']), Struct.pick(held, ['key', 'size', 'etag']));
            assert.deepStrictEqual([whole.info, Struct.omit(part.info, ['digest'])], [held, Struct.omit(held, ['digest'])]);
            assert.include([undefined, held.digest], part.info.digest);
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

    it.effect(
        'lists the objects under a prefix in order up to a limit, and one level of them as objects and folders',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['listed/b', 'listed/sub/c', 'listed/a', 'listed-beside', 'listed/sub/d'], (key) => storage.put(key, key), { discard: true });
            assert.deepStrictEqual(yield* list({ prefix: 'listed/' }), ['listed/a', 'listed/b', 'listed/sub/c', 'listed/sub/d']);
            assert.sameDeepMembers([...(yield* listFolder({ prefix: 'listed/' }))], [{ key: 'listed/a' }, { key: 'listed/b' }, { prefix: 'listed/sub/' }]);
            assert.sameDeepMembers([...(yield* listFolder({ prefix: 'listed', delimiter: '-' }))], [{ key: 'listed/a' }, { key: 'listed/b' }, { key: 'listed/sub/c' }, { key: 'listed/sub/d' }, { prefix: 'listed-' }]);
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
            assert.sameDeepMembers([...(yield* listFolder({ prefix: 'paged/', pageSize: 1 }))], [{ prefix: 'paged/a/' }, { key: 'paged/b' }, { key: 'paged/c' }, { key: 'paged/d' }]);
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
