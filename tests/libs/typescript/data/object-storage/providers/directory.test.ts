import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { Directory } from '@rasm/object-storage/providers/directory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Effect, FileSystem, Latch, Layer, Path, Predicate, Stream } from 'effect';
import { storageCases } from '#/storage-cases';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refusals = (key: string) =>
    ObjectStorage.use((storage) => Effect.all([Effect.flip(storage.head(key)), Effect.flip(storage.get(key)), Effect.flip(storage.put(key, 'replacement')), Effect.flip(storage.delete(key)), Effect.flip(storage.copy('held.txt', key)), Effect.flip(storage.copy(key, 'out.txt'))])).pipe(
        Effect.map((errors) => errors.map(({ operation, reason }) => [operation, reason._tag])),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const platform = Layer.merge(layer, Path.layer);
const directory = Layer.unwrap(FileSystem.FileSystem.use((fs) => Effect.map(fs.makeTempDirectoryScoped(), (root) => Directory.layer({ root })))).pipe(Layer.provide(platform));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(directory)('Directory', (provider) => {
    storageCases(provider, { metadata: false });

    provider.effect.each([
        { name: 'a dot segment', key: 'a/./b' },
        { name: 'a parent segment', key: 'a/../b' },
        { name: 'an empty segment', key: 'a//b' },
        { name: 'a leading slash', key: '/a' },
        { name: 'no characters', key: '' },
        { name: 'a NUL byte', key: 'a\0b.txt' },
        { name: 'a backslash', key: String.raw`a\b.txt` },
    ])(
        'refuses a key with $name in every operation',
        Effect.fnUntraced(function* ({ key }) {
            yield* ObjectStorage.use((storage) => storage.put('held.txt', 'held'));
            assert.deepStrictEqual(
                yield* refusals(key),
                ['head', 'get', 'put', 'delete', 'copy', 'copy'].map((operation) => [operation, 'InvalidKey']),
            );
        }),
    );
});

it.layer(platform)('Directory over files it did not write', (files) => {
    files.effect.each([
        { name: 'a linked file', key: 'file.txt' },
        { name: 'a linked folder', key: 'folder/secret.txt' },
        { name: 'a new file of a linked folder', key: 'folder/new.txt' },
        { name: 'a link to its own root', key: 'self' },
    ])(
        'refuses $name, leaving what lies outside its root as it was',
        Effect.fnUntraced(function* ({ key }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const [root, outside] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
            const secret = path.join(outside, 'secret.txt');
            yield* fs.writeFileString(secret, 'secret');
            yield* fs.writeFileString(path.join(root, 'held.txt'), 'held');
            yield* Effect.all([fs.symlink(secret, path.join(root, 'file.txt')), fs.symlink(outside, path.join(root, 'folder')), fs.symlink(root, path.join(root, 'self'))]);
            assert.deepStrictEqual(
                yield* refusals(key).pipe(Effect.provide(Directory.layer({ root }))),
                ['head', 'get', 'put', 'delete', 'copy', 'copy'].map((operation) => [operation, 'InvalidKey']),
            );
            assert.deepStrictEqual([yield* fs.readDirectory(outside), yield* fs.readFileString(secret)], [['secret.txt'], 'secret']);
        }),
    );

    files.effect(
        'leaves no file of its own behind a failed write',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* fs.makeTempDirectoryScoped();
            const error = ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', 'kept.txt')();
            const failure = yield* ObjectStorage.use((storage) => Effect.flip(storage.put('kept.txt', Stream.make(Uint8Array.of(99)).pipe(Stream.concat(Stream.fail(error)))))).pipe(Effect.provide(Directory.layer({ root })));
            assert.strictEqual(failure, error);
            assert.deepStrictEqual(yield* fs.readDirectory(root), []);
        }),
    );

    files.effect(
        'hides the unfinished write of a stopped process',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* fs.makeTempDirectoryScoped();
            const opened = yield* Latch.make();
            yield* Effect.gen(function* () {
                const storage = yield* ObjectStorage;
                const writing = Stream.make(Uint8Array.of(99)).pipe(Stream.concat(Stream.fromEffectDrain(opened.open.pipe(Effect.andThen(Effect.never)))));
                yield* Effect.forkScoped(storage.put('unfinished.txt', writing));
                yield* opened.await;
                assert.lengthOf(yield* fs.readDirectory(root), 1);
                assertNone(yield* storage.head('unfinished.txt'));
                assert.deepStrictEqual(yield* Stream.runCollect(storage.list()), []);
            }).pipe(Effect.provide(Directory.layer({ root })));
        }),
    );

    files.effect(
        'keeps the files of a folder named as a key',
        Effect.fnUntraced(function* () {
            const root = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const keys = yield* Effect.gen(function* () {
                const storage = yield* ObjectStorage;
                yield* storage.put('folder/file.txt', 'held');
                yield* storage.delete('folder');
                return yield* storage.list().pipe(
                    Stream.map((entry) => (Predicate.isString(entry) ? entry : entry.key)),
                    Stream.runCollect,
                );
            }).pipe(Effect.provide(Directory.layer({ root })));
            assert.deepStrictEqual(keys, ['folder/file.txt']);
        }),
    );
});
