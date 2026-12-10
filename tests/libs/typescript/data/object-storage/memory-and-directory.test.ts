import { mkdir, mkdtemp, readdir, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { Presigned } from '@rasm/object-storage/presigned';
import { Directory } from '@rasm/object-storage/providers/directory';
import { Memory } from '@rasm/object-storage/providers/memory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { ByteSize, Effect, Layer, Option, Path, Predicate, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVALID_KEYS = [
    { label: 'empty key', key: '' },
    { label: 'dot segment', key: '.' },
    { label: 'parent traversal', key: '..' },
    { label: 'nested dot segment', key: 'a/./b' },
    { label: 'nested parent traversal', key: 'a/../b' },
    { label: 'leading parent escape', key: '../secret.txt' },
    { label: 'leading slash', key: '/etc/passwd' },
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

const runContract = (name: string, acquireLayer: Effect.Effect<Layer.Layer<ObjectStorage>>) => {
    it.effect(
        `${name}: performs head, put, get, range, copy, delete, deleteMany, list, serve, and unsupported defaults`,
        Effect.fnUntraced(function* () {
            const storageLayer = yield* acquireLayer;
            yield* Effect.gen(function* () {
                const storage = yield* ObjectStorage;

                assertNone(yield* storage.head('missing.txt'));

                const created = yield* storage.put('docs/hello.txt', 'hello world', { contentType: 'text/plain', ifNoneMatch: '*' });
                assert.strictEqual(created.key, 'docs/hello.txt');
                assert.strictEqual(ByteSize.toNumberUnsafe(created.size), 11);
                assert.isDefined(created.etag);

                const conflict = yield* Effect.flip(storage.put('docs/hello.txt', 'overwrite', { ifNoneMatch: '*' }));
                assert.strictEqual(conflict.reason._tag, 'PreconditionFailed');

                const headed = yield* storage.head('docs/hello.txt').pipe(Effect.flatMap(Effect.fromOption));
                assert.strictEqual(ByteSize.toNumberUnsafe(headed.size), 11);

                const full = yield* storage.get('docs/hello.txt');
                assert.strictEqual(new TextDecoder().decode(yield* full.bytes), 'hello world');

                const partial = yield* storage.get('docs/hello.txt', { range: { start: 6, end: 10 } });
                assert.strictEqual(new TextDecoder().decode(yield* partial.bytes), 'world');

                const copied = yield* storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' });
                assert.strictEqual(copied.key, 'archive/hello.txt');
                assert.strictEqual(ByteSize.toNumberUnsafe(copied.size), 11);

                const copyConflict = yield* Effect.flip(storage.copy('docs/hello.txt', 'archive/hello.txt', { ifNoneMatch: '*' }));
                assert.strictEqual(copyConflict.reason._tag, 'PreconditionFailed');

                const copyMissing = yield* Effect.flip(storage.copy('nope.txt', 'archive/nope.txt'));
                assert.strictEqual(copyMissing.reason._tag, 'NotFound');

                yield* storage.put('docs/sub/nested.txt', new Uint8Array([1, 2, 3]));
                const delimited = yield* Stream.runCollect(storage.list({ prefix: 'docs/', delimiter: '/' }));
                assert.deepStrictEqual(
                    delimited.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                    ['docs/hello.txt', 'docs/sub/'],
                );

                const limited = yield* Stream.runCollect(storage.list({ limit: 1 }));
                assert.strictEqual(limited.length, 1);

                const servedFull = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(
                    Effect.provideService(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt'))),
                );
                assert.strictEqual(servedFull.status, 200);
                assert.strictEqual(yield* Effect.promise(() => HttpServerResponse.toWeb(servedFull).text()), 'hello world');

                const servedRange = yield* storage.serve({ key: 'docs/hello.txt' }).pipe(
                    Effect.provideService(
                        HttpServerRequest.HttpServerRequest,
                        HttpServerRequest.fromWeb(new Request('https://storage.test/docs/hello.txt', { headers: { range: 'bytes=0-4' } })),
                    ),
                );
                assert.strictEqual(servedRange.status, 206);
                assert.strictEqual(yield* Effect.promise(() => HttpServerResponse.toWeb(servedRange).text()), 'hello');

                yield* storage.deleteMany(['docs/hello.txt', 'archive/hello.txt', 'never-existed.txt']);
                assertNone(yield* storage.head('docs/hello.txt'));
                assertNone(yield* storage.head('archive/hello.txt'));

                yield* storage.delete('docs/sub/nested.txt');
                assertNone(yield* storage.head('docs/sub/nested.txt'));

                assert.strictEqual((yield* Effect.flip(storage.endpoint)).reason._tag, 'Unsupported');
                assert.strictEqual((yield* Effect.flip(storage.abortUpload('k', 'up'))).reason._tag, 'Unsupported');
                assert.strictEqual((yield* Effect.flip(storage.sign(Presigned.Request.cases.GetObject.make({ key: 'k' })))).reason._tag, 'Unsupported');
            }).pipe(Effect.provide(storageLayer));
        }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

runContract('memory', Effect.succeed(Memory.layer().pipe(Layer.provide(Digest.layerWebCrypto))));
runContract(
    'directory',
    Effect.scoped(
        Effect.gen(function* () {
            const root = yield* Effect.promise(() => mkdtemp(join(tmpdir(), 'rasm-dir-contract-')));
            return directoryLayer(root).pipe(Layer.merge(Layer.effectDiscard(Effect.addFinalizer(() => Effect.promise(() => rm(root, { recursive: true, force: true }))))));
        }),
    ),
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
        const outsideSecret = join(outside, 'secret.txt');

        yield* Effect.promise(async () => {
            await mkdir(root, { recursive: true });
            await mkdir(outside, { recursive: true });
            await writeFile(outsideSecret, 'TOP-SECRET');
            await symlink(outsideSecret, join(root, 'escape-file.txt'));
            await symlink(outside, join(root, 'escape-dir'));
            await symlink(root, join(root, 'self-root'));
        });

        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;

            assert.strictEqual((yield* Effect.flip(storage.head('escape-file.txt'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.get('escape-file.txt'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.put('escape-file.txt', 'pwned'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.delete('escape-file.txt'))).reason._tag, 'InvalidKey');

            assert.strictEqual((yield* Effect.flip(storage.put('escape-dir/pwned.txt', 'pwned'))).reason._tag, 'InvalidKey');
            assert.strictEqual((yield* Effect.flip(storage.get('escape-dir/secret.txt'))).reason._tag, 'InvalidKey');

            assert.strictEqual((yield* Effect.flip(storage.head('self-root'))).reason._tag, 'InvalidKey');
        }).pipe(Effect.provide(directoryLayer(root)));

        const outsideFiles = yield* Effect.promise(() => readdir(outside));
        assert.deepStrictEqual(outsideFiles, ['secret.txt']);
    }),
);

it.effect(
    'directory cleans up temporary files, hides temp prefix from list, and refuses deleting directories',
    Effect.fnUntraced(function* () {
        const root = yield* makeTempDir;
        yield* Effect.gen(function* () {
            const storage = yield* ObjectStorage;
            yield* storage.put('dir/file.txt', 'abc');

            yield* Effect.promise(() => writeFile(join(root, '.object-storage-tmp-stray'), 'temp'));
            const listed = yield* Stream.runCollect(storage.list());
            assert.deepStrictEqual(
                listed.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                ['dir/file.txt'],
            );

            yield* storage.delete('dir');
            assert.isTrue(Option.isSome(yield* storage.head('dir/file.txt')));
        }).pipe(Effect.provide(directoryLayer(root)));

        const dirEntries = yield* Effect.promise(() => readdir(join(root, 'dir')));
        assert.deepStrictEqual(dirEntries, ['file.txt']);
    }),
);
