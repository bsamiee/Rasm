import { mkdir, mkdtemp, readFile, readdir, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { Presigned } from '@rasm/object-storage/presigned';
import { Directory } from '@rasm/object-storage/providers/directory';
import { Memory } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Effect, Layer, Path, Predicate, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVALID_KEYS = [
    { label: 'empty key', key: '' },
    { label: 'dot segment', key: '.' },
    { label: 'parent traversal', key: '..' },
    { label: 'nested dot segment', key: 'a/./b' },
    { label: 'nested parent traversal', key: 'a/../b' },
    { label: 'leading parent escape', key: '../other-object' },
    { label: 'leading slash', key: '/absolute-object' },
    { label: 'trailing slash', key: 'folder/' },
    { label: 'double slash', key: 'a//b' },
    { label: 'NUL byte', key: 'a\0b.txt' },
    { label: 'backslash separator', key: String.raw`a\b.txt` },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeTempDir = Effect.acquireRelease(
    Effect.promise(() => mkdtemp(join(tmpdir(), 'rasm-object-storage-'))),
    (dir) => Effect.promise(() => rm(dir, { recursive: true, force: true })),
);

const directoryLayer = (root: string) => Directory.layer({ root }).pipe(Layer.provide(Layer.merge(layer, Path.layer)));

const PROVIDERS = [
    { name: 'memory', acquire: Effect.succeed(Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto))) },
    { name: 'directory', acquire: Effect.map(makeTempDir, directoryLayer) },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(PROVIDERS)(
    '$name stores bytes and metadata, heads existing objects, and rejects missing reads',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            assertNone(yield* storage.head('missing.txt'));
            const missing = yield* Effect.flip(storage.get('missing.txt'));
            assert.strictEqual(missing.reason._tag, 'NotFound');
            assert.strictEqual(missing.operation, 'get');

            const created = yield* storage.put('docs/hello.txt', 'hello world', { contentType: 'text/plain' });
            assert.strictEqual(created.key, 'docs/hello.txt');
            assert.strictEqual(ByteSize.toNumberUnsafe(created.size), 11);
            assert.strictEqual(created.contentType, 'text/plain');

            const headed = yield* storage.head('docs/hello.txt').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(headed.key, 'docs/hello.txt');
            assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 11);
            assert.strictEqual(headed.contentType, 'text/plain');
            assert.strictEqual(headed.etag, created.etag);
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('docs/hello.txt'), ({ bytes }) => bytes)), 'hello world');
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name honors create-only writes and keeps the original bytes after rejection',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('object.bin', new Uint8Array([19, 54, 128]), { ifNoneMatch: '*' });
            const conflict = yield* Effect.flip(storage.put('object.bin', 'replacement', { ifNoneMatch: '*' }));
            assert.strictEqual(conflict.reason._tag, 'PreconditionFailed');
            assert.strictEqual(conflict.operation, 'put');
            assert.deepStrictEqual(yield* Effect.flatMap(storage.get('object.bin'), ({ bytes }) => bytes), new Uint8Array([19, 54, 128]));
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name reads an inclusive range without changing full object size',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('object.txt', 'hello world');
            const partial = yield* storage.get('object.txt', { range: { start: 6, end: 10 } });
            assert.strictEqual(new TextDecoder().decode(yield* partial.bytes), 'world');
            assert.strictEqual(ByteSize.toNumberUnsafe(partial.info.size), 5);
            const headed = yield* storage.head('object.txt').pipe(Effect.flatMap(Effect.fromOption));
            assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 11);
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name copies bytes without deleting the source and rejects overwrite or absent source',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('docs/hello.txt', 'hello world');
            const copied = yield* storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' });
            assert.strictEqual(copied.key, 'archive/hello.txt');
            assert.strictEqual(ByteSize.toNumberUnsafe(copied.size), 11);

            yield* storage.put('docs/hello.txt', 'different');
            const conflict = yield* Effect.flip(storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' }));
            assert.strictEqual(conflict.reason._tag, 'PreconditionFailed');
            assert.strictEqual(conflict.operation, 'copy');
            const absent = yield* Effect.flip(storage.copy('missing.txt', 'archive/missing.txt'));
            assert.strictEqual(absent.reason._tag, 'NotFound');
            assert.strictEqual(absent.operation, 'copy');
            assertNone(yield* storage.head('archive/missing.txt'));
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('archive/hello.txt'), ({ bytes }) => bytes)), 'hello world');
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('docs/hello.txt'), ({ bytes }) => bytes)), 'different');
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name lists ordered objects and delimiter groups, respecting the total limit',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('docs/sub/nested.txt', 'nested');
            yield* storage.put('docs/hello.txt', 'top');
            yield* storage.put('archive/hello.txt', 'archive');
            const delimited = yield* Stream.runCollect(storage.list({ prefix: 'docs/', delimiter: '/' }));
            assert.deepStrictEqual(
                delimited.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                ['docs/hello.txt', 'docs/sub/'],
            );
            assert.deepStrictEqual(delimited.filter(Predicate.isString), ['docs/sub/']);
            const limited = yield* Stream.runCollect(storage.list({ limit: 1 }));
            assert.deepStrictEqual(
                limited.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                ['archive/hello.txt'],
            );
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name serves complete HTTP representations and byte ranges',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('docs/hello.txt', 'hello world', { contentType: 'text/plain' });
            const full = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt'))));
            const fullResponse = HttpServerResponse.toWeb(full);
            assert.strictEqual(fullResponse.status, 200);
            assert.strictEqual(fullResponse.headers.get('content-length'), '11');
            assert.strictEqual(yield* Effect.promise(() => fullResponse.text()), 'hello world');

            const range = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt', { headers: { range: 'bytes=0-4' } }))));
            const rangeResponse = HttpServerResponse.toWeb(range);
            assert.strictEqual(rangeResponse.status, 206);
            assert.strictEqual(rangeResponse.headers.get('content-range'), 'bytes 0-4/11');
            assert.strictEqual(rangeResponse.headers.get('content-length'), '5');
            assert.strictEqual(yield* Effect.promise(() => rangeResponse.text()), 'hello');
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name deletes single and grouped objects idempotently without affecting unselected keys',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* Effect.forEach(['a.txt', 'b.txt', 'c.txt', 'kept.txt'], (key) => storage.put(key, key), { discard: true });
            yield* storage.deleteMany(['a.txt', 'b.txt', 'never-existed.txt']);
            yield* storage.delete('c.txt');
            yield* storage.delete('c.txt');
            assertNone(yield* storage.head('a.txt'));
            assertNone(yield* storage.head('b.txt'));
            assertNone(yield* storage.head('c.txt'));
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('kept.txt'), ({ bytes }) => bytes)), 'kept.txt');
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(PROVIDERS)(
    '$name reports unsupported endpoint, sign, and abort operations',
    Effect.fnUntraced(function* ({ acquire }) {
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            const endpoint = yield* Effect.flip(storage.endpoint);
            const abort = yield* Effect.flip(storage.abortUpload('k', 'up'));
            const sign = yield* Effect.flip(storage.sign(Presigned.Request.cases.GetObject.make({ key: 'k' })));
            assert.strictEqual(endpoint.reason._tag, 'Unsupported');
            assert.strictEqual(endpoint.operation, 'endpoint');
            assert.strictEqual(abort.reason._tag, 'Unsupported');
            assert.strictEqual(abort.operation, 'abort');
            assert.strictEqual(sign.reason._tag, 'Unsupported');
            assert.strictEqual(sign.operation, 'sign');
        }).pipe(Effect.provide(yield* acquire));
    }),
);

it.effect.each(INVALID_KEYS)(
    'directory rejects $label with InvalidKey across head, get, put, delete, and copy',
    Effect.fnUntraced(function* ({ key }) {
        const root = yield* makeTempDir;
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('valid.txt', 'ok');

            assert.strictEqual((yield* Effect.flip(storage.head(key))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.get(key))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.put(key, 'x'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.delete(key))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.copy('valid.txt', key))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.copy(key, 'out.txt'))).reason._tag, 'InvalidKey');
        }).pipe(Effect.provide(directoryLayer(root)));
    }),
);

it.effect(
    'directory blocks symlinked file and symlinked directory escapes outside root',
    Effect.fnUntraced(function* () {
        const sandbox = yield* makeTempDir;
        const root = join(sandbox, 'store');
        const outside = join(sandbox, 'outside');
        const outsideFile = join(outside, 'fixture.txt');

        yield* Effect.promise(async () => {
            await mkdir(root, { recursive: true });
            await mkdir(outside, { recursive: true });
            await writeFile(outsideFile, 'original fixture');
            await symlink(outsideFile, join(root, 'escape-file.txt'));
            await symlink(outside, join(root, 'escape-dir'));
            await symlink(root, join(root, 'self-root'));
        });

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assert.strictEqual((yield* Effect.flip(storage.head('escape-file.txt'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.get('escape-file.txt'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.put('escape-file.txt', 'replacement'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.delete('escape-file.txt'))).reason._tag, 'InvalidKey');

            assert.strictEqual((yield* Effect.flip(storage.put('escape-dir/new.txt', 'replacement'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.get('escape-dir/fixture.txt'))).reason._tag, 'InvalidKey');

            assert.strictEqual((yield* Effect.flip(storage.head('self-root'))).reason._tag, 'InvalidKey');
        }).pipe(Effect.provide(directoryLayer(root)));

        const outsideFiles = yield* Effect.promise(() => readdir(outside));
        assert.deepStrictEqual(outsideFiles, ['fixture.txt']);
        assert.strictEqual(yield* Effect.promise(() => readFile(outsideFile, 'utf-8')), 'original fixture');
    }),
);

it.effect(
    'directory hides reserved temporary entries, rolls back a failed write, and preserves directory contents',
    Effect.fnUntraced(function* () {
        const root = yield* makeTempDir;
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('dir/file.txt', 'abc');
            const streamFailure = ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', 'dir/file.txt')();
            const result = yield* Effect.flip(storage.put('dir/file.txt', Stream.make(new Uint8Array([99])).pipe(Stream.concat(Stream.fail(streamFailure)))));
            assert.strictEqual(result, streamFailure);
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('dir/file.txt'), ({ bytes }) => bytes)), 'abc');

            yield* Effect.promise(() => writeFile(join(root, '.object-storage-tmp-stray'), 'temp'));
            const listed = yield* Stream.runCollect(storage.list());
            assert.deepStrictEqual(
                listed.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                ['dir/file.txt'],
            );

            yield* storage.delete('dir');
            assert.strictEqual(new TextDecoder().decode(yield* Effect.flatMap(storage.get('dir/file.txt'), ({ bytes }) => bytes)), 'abc');
        }).pipe(Effect.provide(directoryLayer(root)));

        const dirEntries = yield* Effect.promise(() => readdir(join(root, 'dir')));
        assert.deepStrictEqual(dirEntries, ['file.txt']);
    }),
);
