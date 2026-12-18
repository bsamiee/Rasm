import { mkdir, mkdtemp, readFile, readdir, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { Directory } from '@rasm/object-storage/providers/directory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Effect, Layer, Path, Predicate, Stream } from 'effect';
import { StorageCases } from '#/storage-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INVALID_KEYS = [
    { label: 'nested dot segment', key: 'a/./b' },
    { label: 'nested parent traversal', key: 'a/../b' },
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

// --- [COMPOSITION] ---------------------------------------------------------------------

StorageCases.suite('directory', Effect.map(makeTempDir, directoryLayer));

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
        assert.strictEqual(yield* Effect.promise((signal) => readFile(outsideFile, { encoding: 'utf-8', signal })), 'original fixture');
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
