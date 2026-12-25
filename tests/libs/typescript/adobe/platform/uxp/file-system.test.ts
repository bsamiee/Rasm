import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, FileSystem, Layer, Option, Order, Path, PlatformError, Record, Schema, Stream } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [VALUES] --------------------------------------------------------------------------

const CONTENTS = { 'a/b/c': 'inner', 'a/f': 'beside', 'd/e': 'other' };
const REFUSED = 'copy refused';

// --- [TYPES] ---------------------------------------------------------------------------

const At = Schema.Literals(['a', 'a/b', 'a/b/c', 'd', 'd/e']);
const Text = Schema.String.check(Schema.isMaxLength(6));
const Operation = Schema.TaggedUnion({
    Copy: { from: At, to: At, overwrite: Schema.Boolean },
    CopyFile: { from: At, to: At },
    Exists: { at: At },
    List: { at: At, recursive: Schema.Boolean },
    MakeDirectory: { at: At, recursive: Schema.Boolean },
    Read: { at: At },
    Remove: { at: At, recursive: Schema.Boolean, force: Schema.Boolean },
    Rename: { from: At, to: At },
    Stat: { at: At },
    Write: { at: At, text: Text, flag: Schema.Literals(['w', 'wx', 'a']) },
});
const Offset = Schema.BigInt.check(Schema.isBetweenBigInt({ minimum: -4n, maximum: 8n }));
const FileOperation = Schema.TaggedUnion({ Read: { size: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 6 })), position: Schema.optionalKey(Offset) }, Seek: { offset: Offset, from: Schema.Literals(['start', 'current']) }, Write: { text: Schema.String.check(Schema.isMaxLength(6)) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildFiles = Effect.fnUntraced(function* () {
    const { fs } = yield* fakeUxpRuntime();
    return { module: fs, files: Context.get(yield* Layer.build(UxpHost.layer), FileSystem.FileSystem) };
});
const settle = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) => Effect.match(effect, { onSuccess: (value): unknown => value, onFailure: ({ reason }) => ({ refused: reason._tag }) });
const names = (files: FileSystem.FileSystem, at: string, recursive: boolean) => Effect.map(files.readDirectory(at, { recursive }), Array.sort(Order.String));
const contentsOf = (files: FileSystem.FileSystem, folder: string) =>
    Effect.flatMap(
        names(files, folder, true),
        Effect.forEach((name) => Effect.map(Effect.option(files.readFileString(`${folder}/${name}`)), (text) => [name, text] as const)),
    );
const renew = Effect.fnUntraced(function* (files: FileSystem.FileSystem, folder: string) {
    const { dirname } = yield* Path.Path;
    yield* Effect.flatMap(
        files.readDirectory(folder),
        Effect.forEach((name) => files.remove(`${folder}/${name}`, { recursive: true }), { discard: true }),
    );
    yield* Effect.forEach(Record.toEntries(CONTENTS), ([name, text]) => Effect.andThen(files.makeDirectory(dirname(`${folder}/${name}`), { recursive: true }), files.writeFileString(`${folder}/${name}`, text)), { discard: true });
});
const perform = (files: FileSystem.FileSystem, folder: string) => {
    const under = (at: string) => `${folder}/${at}`;
    return Operation.match({
        Copy: ({ from, to, overwrite }) => Effect.match(files.copy(under(from), under(to), { overwrite }), { onSuccess: (): unknown => 'copied', onFailure: () => REFUSED }),
        CopyFile: ({ from, to }) => settle(files.copyFile(under(from), under(to))),
        Exists: ({ at }) => settle(files.exists(under(at))),
        List: ({ at, recursive }) => settle(names(files, under(at), recursive)),
        MakeDirectory: ({ at, recursive }) => settle(Effect.asVoid(files.makeDirectory(under(at), { recursive }))),
        Read: ({ at }) => settle(files.readFileString(under(at))),
        Remove: ({ at, recursive, force }) => settle(files.remove(under(at), { recursive, force })),
        Rename: ({ from, to }) => settle(files.rename(under(from), under(to))),
        Stat: ({ at }) => settle(Effect.map(files.stat(under(at)), ({ type, size }) => (type === 'File' ? [type, size] : [type]))),
        Write: ({ at, text, flag }) => settle(files.writeFileString(under(at), text, { flag })),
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

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('the file system of UxpHost.layer', (suite) => {
    suite.effect.prop(
        "answers any run of operations on files and folders as Node's file system does, and holds the same tree after each",
        { operations: Schema.Array(Operation).check(Schema.isMaxLength(24)) },
        Effect.fnUntraced(function* ({ operations }) {
            const [{ files }, node, ours, theirs] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder({}), temporaryFolder({})]);
            const start = Effect.andThen(renew(files, ours), renew(node, theirs));
            const answer = perform(files, ours);
            const expected = perform(node, theirs);
            yield* start;
            yield* Effect.forEach(
                operations,
                Effect.fnUntraced(function* (operation) {
                    const answered = yield* answer(operation);
                    assert.deepStrictEqual(answered, yield* expected(operation));
                    yield* answered === REFUSED ? start : Effect.void;
                    assert.deepStrictEqual(yield* contentsOf(files, ours), yield* contentsOf(node, theirs));
                }),
                { discard: true },
            );
        }, Effect.scoped),
    );

    suite.effect.prop(
        "keeps the position of an open file as Node's file system does through any run of reads, writes and seeks",
        { flag: Schema.Literals(['r', 'r+', 'w+', 'a+']), operations: Schema.Array(FileOperation).check(Schema.isMaxLength(12)) },
        Effect.fnUntraced(function* ({ flag, operations }) {
            const [{ files }, node, ours, theirs] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder({ held: 'abcdef' }), temporaryFolder({ held: 'abcdef' })]);
            const run = (host: FileSystem.FileSystem, folder: string) => Effect.flatMap(host.open(`${folder}/held`, { flag }), (file) => Effect.forEach(operations, operate(file)));
            assert.deepStrictEqual(yield* run(files, ours), yield* run(node, theirs));
            assert.strictEqual(yield* node.readFileString(`${ours}/held`), yield* node.readFileString(`${theirs}/held`));
        }, Effect.scoped),
    );

    suite.effect.each([{ overwrite: true }, { overwrite: false }])(
        "leaves in a folder it copies into what Node's file system leaves there, with overwrite $overwrite",
        Effect.fnUntraced(function* ({ overwrite }) {
            const tree = { 'from/both': 'copied', 'from/deep/new': 'new', 'to/both': 'kept', 'to/own': 'own' };
            const [{ files }, node, ours, theirs] = yield* Effect.all([buildFiles(), FileSystem.FileSystem, temporaryFolder(tree), temporaryFolder(tree)]);
            yield* files.copy(`${ours}/from`, `${ours}/to`, { overwrite });
            yield* node.copy(`${theirs}/from`, `${theirs}/to`, { overwrite });
            assert.deepStrictEqual(yield* contentsOf(files, ours), yield* contentsOf(node, theirs));
        }, Effect.scoped),
    );

    suite.effect.each([{ force: true }, { force: false }])(
        'removes a folder whole though a file listed in each folder is gone by then, with force $force',
        Effect.fnUntraced(function* ({ force }) {
            const [{ files, module }, at] = yield* Effect.all([buildFiles(), temporaryFolder({ 'whole/kept.txt': 'kept', 'whole/deep/inner.txt': 'inner' })]);
            const { readdir } = module;
            Object.assign(module, { readdir: (path: string) => readdir(path).then((listed) => ['gone.txt', ...listed]) });
            yield* files.remove(`${at}/whole`, { recursive: true, force });
            assert.isFalse(yield* files.exists(`${at}/whole`));
        }),
    );

    suite.effect(
        'streams a file in pieces, writes one from a stream, and finds files by a pattern',
        Effect.fnUntraced(function* () {
            const [{ files }, at] = yield* Effect.all([buildFiles(), temporaryFolder({ 'kept.txt': 'kept as written', 'deep/other.bin': 'other' })]);
            yield* files.stream(`${at}/kept.txt`, { offset: 2, bytesToRead: 7, chunkSize: 3 }).pipe(Stream.run(files.sink(`${at}/deep/part.txt`)));
            assert.deepStrictEqual([yield* files.readFileString(`${at}/deep/part.txt`), Array.sort(yield* files.glob('**/*.txt', { root: at }), Order.String)], ['pt as w', ['deep/part.txt', 'kept.txt']]);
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
            const thrown = [code, { code }];
            const failures = yield* Effect.forEach(thrown, (cause) =>
                Effect.suspend(() => {
                    Object.assign(module, { lstat: vi.fn<() => Promise<never>>().mockRejectedValue(cause) });
                    return Effect.flip(files.stat('/locked'));
                }),
            );
            assert.deepStrictEqual(
                failures.map((failure) => [failure.reason._tag, failure.reason.cause]),
                thrown.map((cause) => [reason, cause]),
            );
        }),
    );

    suite.effect(
        'keeps a temporary file and a temporary folder until their scope closes',
        Effect.fnUntraced(function* () {
            const { files } = yield* buildFiles();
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
        'ends a write the host takes no byte of',
        Effect.fnUntraced(function* () {
            const [{ files, module }, at] = yield* Effect.all([buildFiles(), temporaryFolder({ full: '' })]);
            Object.assign(module, { write: () => Promise.resolve({ bytesWritten: 0 }) });
            const file = yield* files.open(`${at}/full`, { flag: 'w' });
            assert.deepStrictEqual(yield* settle(file.writeAll(new Uint8Array([1]))), { refused: 'WriteZero' });
        }),
    );

    suite.effect.each<{ readonly asked: string; readonly run: (files: FileSystem.FileSystem, at: string) => Effect.Effect<void, PlatformError.PlatformError> }>([
        { asked: 'a truncation', run: (files, at) => files.truncate(at, 1) },
        { asked: 'a copy that keeps its timestamps', run: (files, at) => files.copy(at, `${at}.copy`, { preserveTimestamps: true }) },
        { asked: 'whether a file is writable', run: (files, at) => files.access(at, { writable: true }) },
    ])(
        'refuses $asked, which UXP has no call for, and leaves the file alone',
        Effect.fnUntraced(function* ({ run }) {
            const [{ files }, at] = yield* Effect.all([buildFiles(), temporaryFolder({ 'kept.txt': 'kept' })]);
            assert.instanceOf((yield* Effect.flip(run(files, `${at}/kept.txt`))).reason, PlatformError.BadArgument);
            assert.deepStrictEqual([yield* files.readDirectory(at), yield* files.readFileString(`${at}/kept.txt`)], [['kept.txt'], 'kept']);
        }),
    );
});
