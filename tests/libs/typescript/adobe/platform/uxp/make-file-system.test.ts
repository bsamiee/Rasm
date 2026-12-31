import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, FileSystem, Layer, Option, Order, Path, PlatformError, Record, Schema, Stream } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [VALUES] --------------------------------------------------------------------------

const REFUSED = 'copy refused';

// --- [TYPES] ---------------------------------------------------------------------------

const EntryPath = Schema.Literals(['a', 'a/b', 'a/b/c', 'd', 'd/e']);
const Text = Schema.String.check(Schema.isMaxLength(6));

const Operation = Schema.TaggedUnion({
    Copy: { from: EntryPath, to: EntryPath, overwrite: Schema.Boolean },
    CopyFile: { from: EntryPath, to: EntryPath },
    Exists: { path: EntryPath },
    List: { path: EntryPath, recursive: Schema.Boolean },
    MakeDirectory: { path: EntryPath, recursive: Schema.Boolean },
    Read: { path: EntryPath },
    Remove: { path: EntryPath, recursive: Schema.Boolean, force: Schema.Boolean },
    Rename: { from: EntryPath, to: EntryPath },
    Stat: { path: EntryPath },
    Write: { path: EntryPath, text: Text, flag: Schema.Literals(['w', 'wx', 'a']) },
});

const Offset = Schema.BigInt.check(Schema.isBetweenBigInt({ minimum: -4n, maximum: 8n }));
const FileOperation = Schema.TaggedUnion({ Read: { size: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 6 })), position: Schema.optionalKey(Offset) }, Seek: { offset: Offset, from: Schema.Literals(['start', 'current']) }, Write: { text: Schema.String.check(Schema.isMaxLength(6)) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const listNames = (files: FileSystem.FileSystem, folder: string, recursive: boolean) => Effect.map(files.readDirectory(folder, { recursive }), Array.sort(Order.String));
const settle = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => Effect.match(effect, { onSuccess: (value): unknown => value, onFailure: ({ reason }) => ({ refusal: reason._tag }) });

const contentsOf = (files: FileSystem.FileSystem, folder: string) =>
    Effect.flatMap(
        listNames(files, folder, true),
        Effect.forEach((name) => Effect.map(Effect.option(files.readFileString(`${folder}/${name}`)), (text) => [name, text] as const)),
    );

const perform = (files: FileSystem.FileSystem, folder: string) => {
    const resolve = (path: string) => `${folder}/${path}`;
    return Operation.match({
        Copy: ({ from, to, overwrite }) => Effect.match(files.copy(resolve(from), resolve(to), { overwrite }), { onSuccess: (): unknown => 'copied', onFailure: () => REFUSED }),
        CopyFile: ({ from, to }) => settle(files.copyFile(resolve(from), resolve(to))),
        Exists: ({ path }) => settle(files.exists(resolve(path))),
        List: ({ path, recursive }) => settle(listNames(files, resolve(path), recursive)),
        MakeDirectory: ({ path, recursive }) => settle(Effect.asVoid(files.makeDirectory(resolve(path), { recursive }))),
        Read: ({ path }) => settle(files.readFileString(resolve(path))),
        Remove: ({ path, recursive, force }) => settle(files.remove(resolve(path), { recursive, force })),
        Rename: ({ from, to }) => settle(files.rename(resolve(from), resolve(to))),
        Stat: ({ path }) => settle(Effect.map(files.stat(resolve(path)), ({ type, size }) => (type === 'File' ? [type, size] : [type]))),
        Write: ({ path, text, flag }) => settle(files.writeFileString(resolve(path), text, { flag })),
    });
};

const operate = (file: FileSystem.File) =>
    FileOperation.match({
        Read: ({ size, ...options }) =>
            settle(
                Effect.map(
                    file.readAlloc(size, options),
                    Option.map((bytes) => new TextDecoder().decode(bytes)),
                ),
            ),
        Seek: ({ offset, from }) => settle(file.seek(offset, from)),
        Write: ({ text }) => settle(file.writeAll(new TextEncoder().encode(text))),
    });

// --- [FIXTURES] ------------------------------------------------------------------------

const CONTENTS = { 'a/b/c': 'inner', 'a/f': 'beside', 'd/e': 'other' };

const buildFiles = Effect.fnUntraced(function* () {
    const { fs } = yield* fakeUxpRuntime();
    return { module: fs, files: Context.get(yield* Layer.build(UxpHost.layer), FileSystem.FileSystem) };
});

const reset = Effect.fnUntraced(function* (files: FileSystem.FileSystem, folder: string) {
    const { dirname } = yield* Path.Path;
    yield* Effect.flatMap(
        files.readDirectory(folder),
        Effect.forEach((name) => files.remove(`${folder}/${name}`, { recursive: true }), { discard: true }),
    );
    yield* Effect.forEach(Record.toEntries(CONTENTS), ([name, text]) => Effect.andThen(files.makeDirectory(dirname(`${folder}/${name}`), { recursive: true }), files.writeFileString(`${folder}/${name}`, text)), { discard: true });
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('the file system of UxpHost.layer', (suite) => {
    suite.effect.prop(
        "answers any run of operations on files and folders as Node's file system does, and holds the same tree after each",
        { operations: Schema.Array(Operation).check(Schema.isMaxLength(24)) },
        Effect.fnUntraced(function* ({ operations }) {
            const [{ files }, node, uxpFolder, nodeFolder] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder({}), temporaryFolder({})]);
            const start = Effect.andThen(reset(files, uxpFolder), reset(node, nodeFolder));
            const answer = perform(files, uxpFolder);
            const expected = perform(node, nodeFolder);
            yield* start;
            yield* Effect.forEach(
                operations,
                Effect.fnUntraced(function* (operation) {
                    const result = yield* answer(operation);
                    assert.deepStrictEqual(result, yield* expected(operation));
                    yield* result === REFUSED ? start : Effect.void;
                    assert.deepStrictEqual(yield* contentsOf(files, uxpFolder), yield* contentsOf(node, nodeFolder));
                }),
                { discard: true },
            );
        }, Effect.scoped),
    );

    suite.effect.prop(
        "keeps the position of an open file as Node's file system does through any run of reads, writes and seeks",
        { flag: Schema.Literals(['r', 'r+', 'w+', 'a+']), operations: Schema.Array(FileOperation).check(Schema.isMaxLength(12)) },
        Effect.fnUntraced(function* ({ flag, operations }) {
            const [{ files }, node, uxpFolder, nodeFolder] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder({ text: 'abcdef' }), temporaryFolder({ text: 'abcdef' })]);
            const run = (host: FileSystem.FileSystem, folder: string) => Effect.flatMap(host.open(`${folder}/text`, { flag }), (file) => Effect.forEach(operations, operate(file)));
            assert.deepStrictEqual(yield* run(files, uxpFolder), yield* run(node, nodeFolder));
            assert.strictEqual(yield* node.readFileString(`${uxpFolder}/text`), yield* node.readFileString(`${nodeFolder}/text`));
        }, Effect.scoped),
    );

    suite.effect.each([{ overwrite: true }, { overwrite: false }])(
        "leaves in a folder it copies into what Node's file system leaves there, with overwrite $overwrite",
        Effect.fnUntraced(function* ({ overwrite }) {
            const tree = { 'from/both': 'copied', 'from/deep/new': 'new', 'to/both': 'kept', 'to/own': 'own' };
            const [{ files }, node, uxpFolder, nodeFolder] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder(tree), temporaryFolder(tree)]);
            yield* files.copy(`${uxpFolder}/from`, `${uxpFolder}/to`, { overwrite });
            yield* node.copy(`${nodeFolder}/from`, `${nodeFolder}/to`, { overwrite });
            assert.deepStrictEqual(yield* contentsOf(files, uxpFolder), yield* contentsOf(node, nodeFolder));
        }, Effect.scoped),
    );

    suite.effect.each([{ force: true }, { force: false }])(
        'removes a folder whole though a file listed in each folder is gone by then, with force $force',
        Effect.fnUntraced(function* ({ force }) {
            const [{ files, module }, folder] = yield* Effect.all([buildFiles(), temporaryFolder({ 'whole/kept.txt': 'kept', 'whole/deep/inner.txt': 'inner' })]);
            const { readdir } = module;
            Object.assign(module, { readdir: (path: string) => readdir(path).then((names) => ['gone.txt', ...names]) });
            yield* files.remove(`${folder}/whole`, { recursive: true, force });
            assert.isFalse(yield* files.exists(`${folder}/whole`));
        }),
    );

    suite.effect(
        'streams a file in pieces, writes one from a stream, and finds files by a pattern',
        Effect.fnUntraced(function* () {
            const [{ files }, folder] = yield* Effect.all([buildFiles(), temporaryFolder({ 'kept.txt': 'kept as written', 'deep/other.bin': 'other' })]);
            yield* files.stream(`${folder}/kept.txt`, { offset: 2, bytesToRead: 7, chunkSize: 3 }).pipe(Stream.run(files.sink(`${folder}/deep/part.txt`)));
            assert.deepStrictEqual([yield* files.readFileString(`${folder}/deep/part.txt`), Array.sort(yield* files.glob('**/*.txt', { root: folder }), Order.String)], ['pt as w', ['deep/part.txt', 'kept.txt']]);
        }),
    );

    suite.effect.each([
        { code: -4058, reason: 'NotFound' },
        { code: -4075, reason: 'AlreadyExists' },
        { code: -4048, reason: 'PermissionDenied' },
        { code: -4082, reason: 'Busy' },
        { code: -4051, reason: 'DirectoryNotEmpty' },
        { code: -4052, reason: 'BadResource' },
        { code: -5, reason: 'Unknown' },
    ])(
        'reads the libuv code $code Windows answers as $reason, thrown alone or as the code of an object, and keeps what was thrown',
        Effect.fnUntraced(function* ({ code, reason }) {
            const { files, module } = yield* buildFiles();
            const causes = [code, { code }];
            const failures = yield* Effect.forEach(causes, (cause) =>
                Effect.suspend(() => {
                    Object.assign(module, { lstat: vi.fn<() => Promise<never>>().mockRejectedValue(cause) });
                    return Effect.flip(files.stat('/locked'));
                }),
            );
            assert.deepStrictEqual(
                failures.map((failure) => [failure.reason._tag, failure.reason.cause]),
                causes.map((cause) => [reason, cause]),
            );
        }),
    );

    suite.effect(
        'keeps a temporary file and a temporary folder until their scope closes',
        Effect.fnUntraced(function* () {
            const { files } = yield* buildFiles();
            const [file, folder] = yield* Effect.scoped(
                Effect.gen(function* () {
                    const temporary = yield* Effect.all([files.makeTempFileScoped({ suffix: '.png' }), files.makeTempDirectoryScoped()]);
                    yield* files.writeFileString(`${temporary[1]}/inner.txt`, 'inner');
                    assert.deepStrictEqual(yield* Effect.forEach(temporary, files.exists), [true, true]);
                    return temporary;
                }),
            );
            assert.deepStrictEqual([file.endsWith('.png'), yield* files.exists(file), yield* files.exists(folder)], [true, false, false]);
        }),
    );

    suite.effect(
        'ends a write the host takes no byte of',
        Effect.fnUntraced(function* () {
            const [{ files, module }, folder] = yield* Effect.all([buildFiles(), temporaryFolder({ full: '' })]);
            Object.assign(module, { write: () => Promise.resolve({ bytesWritten: 0 }) });
            const file = yield* files.open(`${folder}/full`, { flag: 'w' });
            assert.deepStrictEqual(yield* settle(file.writeAll(new Uint8Array([1]))), { refusal: 'WriteZero' });
        }),
    );

    suite.effect.each<{ readonly operation: string; readonly run: (files: FileSystem.FileSystem, file: string) => Effect.Effect<void, PlatformError.PlatformError> }>([
        { operation: 'a truncation', run: (files, file) => files.truncate(file, 1) },
        { operation: 'a copy that keeps its timestamps', run: (files, file) => files.copy(file, `${file}.copy`, { preserveTimestamps: true }) },
        { operation: 'whether a file is writable', run: (files, file) => files.access(file, { writable: true }) },
    ])(
        'refuses $operation, which UXP has no call for, and leaves the file alone',
        Effect.fnUntraced(function* ({ run }) {
            const [{ files }, folder] = yield* Effect.all([buildFiles(), temporaryFolder({ 'kept.txt': 'kept' })]);
            assert.instanceOf((yield* Effect.flip(run(files, `${folder}/kept.txt`))).reason, PlatformError.BadArgument);
            assert.deepStrictEqual([yield* files.readDirectory(folder), yield* files.readFileString(`${folder}/kept.txt`)], [['kept.txt'], 'kept']);
        }),
    );
});
