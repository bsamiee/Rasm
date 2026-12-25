import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { DirectoryProvider } from '@rasm/object-storage/providers/directory';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Context, Effect, FileSystem, Latch, Layer, Path, Record, Ref, Stream, Struct } from 'effect';
import { storageCases } from '#/storage-cases';

// --- [TYPES] ---------------------------------------------------------------------------

class Root extends Context.Service<Root, string>()('@rasm/test-object-storage/providers/directory.test/Root') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observe = Effect.fnUntraced(function* (prefix: string) {
    const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Root]);
    const names = yield* fs.readDirectory(path.join(root, prefix), { recursive: true }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])));
    const files = yield* Effect.filter(names, (name) => Effect.map(fs.stat(path.join(root, prefix, name)), ({ type }) => type === 'File'));
    return Record.fromEntries(yield* Effect.forEach(files, (name) => Effect.map(fs.readFile(path.join(root, prefix, name)), (body) => [`${prefix}${name}`, { body }] as const)));
}, Effect.orDie);

const refusals = (key: string) =>
    ObjectStorage.use((storage) => Effect.all([Effect.flip(storage.head(key)), Effect.flip(storage.get(key)), Effect.flip(storage.put(key, 'replacement')), Effect.flip(storage.delete(key)), Effect.flip(storage.copy('held.txt', key)), Effect.flip(storage.copy(key, 'out.txt'))])).pipe(
        Effect.map((errors) => errors.map(({ subject, reason }) => [subject, reason._tag])),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const platform = Layer.merge(layer, Path.layer);
const temporaryRoot = Layer.effect(
    Root,
    FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()),
);
const directory = Layer.unwrap(Root.useSync((path) => DirectoryProvider.layer({ root: path }))).pipe(Layer.provideMerge(temporaryRoot), Layer.provideMerge(platform));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(directory)('DirectoryProvider', (provider) => {
    storageCases(provider, { attributes: [], invalidKeys: ['', '.', '..', 'a/./b', 'a/../b', 'a//b', '/a', 'a\0b.txt', String.raw`a\b.txt`], runs: 100, observe });

    provider.effect(
        'gives each of many files of one size, written in the same moment, an ETag of its own',
        Effect.fnUntraced(function* () {
            const storage = yield* ObjectStorage;
            const stored = yield* Effect.forEach(Array.range(100, 299), (body) => storage.put('replaced', `${body}`), { concurrency: 'unbounded' });
            assert.lengthOf(Array.dedupe(stored.map(Struct.get('etag'))), stored.length);
        }),
    );
});

it.layer(platform)('DirectoryProvider over files it did not write', (files) => {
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
                yield* refusals(key).pipe(Effect.provide(DirectoryProvider.layer({ root }))),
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
            const failure = yield* ObjectStorage.use((storage) => Effect.flip(storage.put('kept.txt', Stream.make(Uint8Array.of(99)).pipe(Stream.concat(Stream.fail('cut' as const)))))).pipe(Effect.provide(DirectoryProvider.layer({ root })));
            assert.deepStrictEqual([failure, yield* fs.readDirectory(root)], ['cut', []]);
        }),
    );

    files.effect(
        'reads the file it described after another took its place',
        Effect.fnUntraced(function* () {
            const root = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const first = 'a'.repeat(1024 * 1024);
            const bytes = yield* Effect.gen(function* () {
                const storage = yield* ObjectStorage;
                yield* storage.put('replaced.txt', first);
                const object = yield* storage.get('replaced.txt');
                yield* storage.put('replaced.txt', 'b'.repeat(7));
                return yield* object.bytes;
            }).pipe(Effect.provide(DirectoryProvider.layer({ root })));
            assert.strictEqual(new TextDecoder().decode(bytes), first);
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
            }).pipe(Effect.provide(DirectoryProvider.layer({ root })));
        }),
    );

    files.effect(
        'lists a prefix from the folders it leads through and those under it alone',
        Effect.fnUntraced(function* () {
            const [fs, path, read] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Ref.make(Array.empty<string>())]);
            const root = yield* fs.makeTempDirectoryScoped();
            const recorded = { ...fs, readDirectoryEntries: (folder: string) => Effect.andThen(Ref.update(read, Array.append(path.relative(root, folder))), fs.readDirectoryEntries(folder)) };
            const keys = yield* Effect.gen(function* () {
                const storage = yield* ObjectStorage;
                yield* Effect.forEach(['plans/level-1/a.svg', 'plans/level-1/rooms/b.svg', 'plans/level-2/c.svg', 'photos/2026/d.jpg', 'plans.txt'], (key) => storage.put(key, key), { discard: true });
                return yield* storage.list({ prefix: 'plans/level-1' }).pipe(Stream.map(Struct.get('key')), Stream.runCollect);
            }).pipe(Effect.provide(DirectoryProvider.layer({ root })), Effect.provideService(FileSystem.FileSystem, recorded));
            assert.deepStrictEqual(keys, ['plans/level-1/a.svg', 'plans/level-1/rooms/b.svg']);
            assert.deepStrictEqual(yield* Ref.get(read), ['', 'plans', 'plans/level-1', 'plans/level-1/rooms']);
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
                return yield* storage.list().pipe(Stream.map(Struct.get('key')), Stream.runCollect);
            }).pipe(Effect.provide(DirectoryProvider.layer({ root })));
            assert.deepStrictEqual(keys, ['folder/file.txt']);
        }),
    );
});
