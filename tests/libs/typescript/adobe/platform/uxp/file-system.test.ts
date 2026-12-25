import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, FileSystem, Layer, Option, Order, PlatformError, Stream } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = Effect.fnUntraced(function* () {
    const { fs } = yield* fakeUxpRuntime();
    return { module: fs, files: Context.get(yield* Layer.build(UxpHost.layer), FileSystem.FileSystem) };
});

const outcomeOf = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => Effect.match(effect, { onSuccess: () => 'Done', onFailure: ({ reason }) => reason._tag });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('the file system of UxpHost.layer', (suite) => {
    suite.effect.each<{ readonly does: string; readonly run: (files: FileSystem.FileSystem, folder: string) => Effect.Effect<unknown, PlatformError.PlatformError> }>([
        { does: 'writes, appends to and reads a text file', run: (files, at) => Effect.andThen(files.writeFileString(`${at}/new.txt`, 'سلام'), files.writeFileString(`${at}/new.txt`, ' world', { flag: 'a' })).pipe(Effect.andThen(files.readFileString(`${at}/new.txt`))) },
        { does: 'tells a present path from a missing one', run: (files, at) => Effect.all([files.exists(`${at}/kept.txt`), files.exists(`${at}/deep`), files.exists(`${at}/absent`)]) },
        { does: 'refuses to read a missing file', run: (files, at) => outcomeOf(files.readFile(`${at}/absent`)) },
        { does: 'refuses to remove a folder that holds files, and removes it with them when asked', run: (files, at) => Effect.all([outcomeOf(files.remove(`${at}/deep`)), files.remove(`${at}/deep`, { recursive: true }), files.exists(`${at}/deep`)]) },
        { does: 'refuses to remove a missing path, and passes over it when forced', run: (files, at) => Effect.all([outcomeOf(files.remove(`${at}/absent`)), files.remove(`${at}/absent`, { force: true })]) },
        { does: 'makes a nested folder, and refuses one that is there', run: (files, at) => Effect.all([Effect.asVoid(files.makeDirectory(`${at}/a/b/c`, { recursive: true })), outcomeOf(files.makeDirectory(`${at}/a`)), files.exists(`${at}/a/b/c`)]) },
        { does: 'lists a folder, alone and with everything below it', run: (files, at) => Effect.map(Effect.all([files.readDirectory(at), files.readDirectory(at, { recursive: true })]), Array.map(Array.sort(Order.String))) },
        { does: 'finds files by a pattern', run: (files, at) => Effect.map(files.glob('**/*.txt', { root: at }), Array.sort(Order.String)) },
        { does: 'renames a file over another', run: (files, at) => Effect.andThen(files.rename(`${at}/kept.txt`, `${at}/deep/inner.txt`), Effect.all([files.exists(`${at}/kept.txt`), files.readFileString(`${at}/deep/inner.txt`)])) },
        { does: 'copies a file', run: (files, at) => Effect.andThen(files.copyFile(`${at}/kept.txt`, `${at}/copy.txt`), files.readFileString(`${at}/copy.txt`)) },
        {
            does: 'streams a file in pieces from an offset',
            run: (files, at) =>
                files.stream(`${at}/kept.txt`, { offset: 2, bytesToRead: 7, chunkSize: 3 }).pipe(
                    Stream.map((bytes) => new TextDecoder().decode(bytes)),
                    Stream.runCollect,
                ),
        },
        { does: 'writes a file from a stream', run: (files, at) => Stream.make('one ', 'two').pipe(Stream.encodeText, Stream.run(files.sink(`${at}/sunk.txt`)), Effect.andThen(files.readFileString(`${at}/sunk.txt`))) },
    ])(
        "$does as Node's file system does",
        Effect.fnUntraced(function* ({ run }) {
            const [{ files }, node] = yield* Effect.all([hosted(), FileSystem.FileSystem]);
            const contents = { 'kept.txt': 'kept as written', 'deep/inner.txt': 'inner', 'deep/other.bin': 'other' };
            const [ours, theirs] = yield* Effect.all([temporaryFolder(contents), temporaryFolder(contents)]);
            assert.deepStrictEqual(yield* run(files, ours), yield* run(node, theirs));
        }),
    );

    suite.effect.each([
        { code: -4058, reason: 'NotFound' },
        { code: -4075, reason: 'AlreadyExists' },
        { code: -4048, reason: 'PermissionDenied' },
        { code: -4082, reason: 'Busy' },
        { code: -4051, reason: 'DirectoryNotEmpty' },
        { code: -5, reason: 'Unknown' },
    ])(
        'reads the libuv code $code Windows answers as $reason, thrown alone or as the code of an object',
        Effect.fnUntraced(function* ({ code, reason }) {
            const { files, module } = yield* hosted();
            const reasons = yield* Effect.forEach([code, { code }], (thrown) =>
                Effect.suspend(() => {
                    Object.assign(module, { lstat: vi.fn<() => Promise<never>>().mockRejectedValue(thrown) });
                    return outcomeOf(files.stat('/locked'));
                }),
            );
            assert.deepStrictEqual(reasons, [reason, reason]);
        }),
    );

    suite.effect(
        'keeps a temporary file and a temporary folder until their scope closes',
        Effect.fnUntraced(function* () {
            const { files } = yield* hosted();
            const [file, folder] = yield* Effect.scoped(
                Effect.gen(function* () {
                    const made = yield* Effect.all([files.makeTempFileScoped({ suffix: '.png' }), files.makeTempDirectoryScoped()]);
                    yield* files.writeFileString(`${made[1]}/inner.txt`, 'inner');
                    assert.deepStrictEqual(yield* Effect.forEach(made, files.exists), [true, true]);
                    return made;
                }),
            );
            assert.deepStrictEqual([file.endsWith('.png'), yield* files.exists(file), yield* files.exists(folder)], [true, false, false]);
        }),
    );

    suite.effect(
        'refuses an operation UXP has no call for, and leaves the file alone',
        Effect.fnUntraced(function* () {
            const [{ files }, at] = yield* Effect.all([hosted(), temporaryFolder({ 'kept.txt': 'kept' })]);
            const refused = yield* Effect.flip(files.truncate(`${at}/kept.txt`, 1));
            assert.instanceOf(refused.reason, PlatformError.BadArgument);
            assert.strictEqual(yield* files.readFileString(`${at}/kept.txt`), 'kept');
        }),
    );

    suite.effect(
        'moves one position through reads and writes of an open file, and none for a read at a stated one',
        Effect.fnUntraced(function* () {
            const [{ files }, at] = yield* Effect.all([hosted(), temporaryFolder({ 'kept.txt': 'abcdef' })]);
            const file = yield* files.open(`${at}/kept.txt`, { flag: 'r+' });
            const text = (size: number, options?: Parameters<FileSystem.File['readAlloc']>[1]) =>
                Effect.map(
                    file.readAlloc(size, options),
                    Option.map((bytes) => new TextDecoder().decode(bytes)),
                );
            assert.deepStrictEqual(yield* Effect.all([text(2), text(2, { position: 0n }), text(1)]), [Option.some('ab'), Option.some('ab'), Option.some('c')]);
            yield* file.writeAll(new TextEncoder().encode('X'));
            yield* file.seek(-2n, 'current');
            assert.deepStrictEqual([yield* text(9), yield* text(9)], [Option.some('cXef'), Option.none()]);
        }),
    );
});
