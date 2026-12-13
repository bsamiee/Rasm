import { constants, cp, link, lstat, open } from 'node:fs/promises';
import { platform } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Boolean, Effect, Exit, FileSystem, Option, PathFilter, PlatformError, Predicate, Ref, Schedule, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DARWIN_COPYFILE_ALL = 0xf;
const DARWIN_COPYFILE_RECURSIVE = 1 << 15;
const DARWIN_COPYFILE_CLONE = 1 << 24;
const DARWIN_RENAME_EXCL = 4;
const DARWIN_AT_FDCWD = -2;
const LINUX_RENAME_NOREPLACE = 1;
const LINUX_AT_FDCWD = -100;
const RENAME_EXCHANGE = 2;
const LOCK_EX = 2;
const LOCK_NB = 4;
const LOCK_RETRY = Schedule.spaced('20 millis');
const FILES = PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const io = <A>(method: string, pathOrDescriptor: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }) });

const entry = (at: string) => io('lstat', at, () => lstat(at, { bigint: true })).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));

const overlaps = (one: string, other: string): boolean => {
    const between = relative(one, other);
    return !isAbsolute(between) && between !== '..' && !between.startsWith(`..${sep}`);
};

const native = Effect.fnUntraced(function* () {
    const darwin = platform() === 'darwin';
    const { DynamicLibrary, getInt32 } = yield* io('import', 'node:ffi', () => import('node:ffi'));
    const library = yield* Effect.acquireDisposable(Effect.try({ try: () => new DynamicLibrary(null), catch: (cause) => systemError({ module: 'FileSystem', method: 'dlopen', cause }) }));
    const errno = library.getFunction(darwin ? '__error' : '__errno_location', { arguments: [], return: 'pointer' });
    const renameMethod = darwin ? 'renameatx_np' : 'renameat2';
    const rename = library.getFunction(renameMethod, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' });
    const cwd = darwin ? DARWIN_AT_FDCWD : LINUX_AT_FDCWD;
    const invoke = (method: string, pathOrDescriptor: string, call: () => number) => {
        const failed = (cause: unknown) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause });
        return Effect.try({ try: () => call() && -getInt32(errno()), catch: failed }).pipe(
            Effect.filterOrFail(
                (code) => code === 0,
                (code) => failed(Object.assign(new Error(getSystemErrorMessage(code)), { code: getSystemErrorName(code), errno: code })),
            ),
            Effect.asVoid,
        );
    };
    const move = (from: string, to: string, flags: number) => invoke(renameMethod, `${from} -> ${to}`, () => rename(cwd, from, cwd, to, flags));
    const copyfile = darwin ? library.getFunction('copyfile', { arguments: ['string', 'string', 'pointer', 'uint32'], return: 'int32' }) : undefined;
    const flock = library.getFunction('flock', { arguments: ['int32', 'int32'], return: 'int32' });
    return {
        copy: copyfile === undefined ? undefined : (from: string, to: string) => invoke('copyfile', `${from} -> ${to}`, () => copyfile(from, to, 0n, DARWIN_COPYFILE_ALL | DARWIN_COPYFILE_RECURSIVE | DARWIN_COPYFILE_CLONE)),
        exchange: (from: string, to: string) => move(from, to, RENAME_EXCHANGE),
        create: (from: string, to: string) => move(from, to, darwin ? DARWIN_RENAME_EXCL : LINUX_RENAME_NOREPLACE),
        lock: Effect.fnUntraced(function* (directory: string) {
            const { fd } = yield* Effect.acquireDisposable(io('open', directory, () => open(directory, constants.O_RDONLY | constants.O_DIRECTORY)));
            yield* invoke('flock', directory, () => flock(fd, LOCK_EX | LOCK_NB)).pipe(Effect.retry({ schedule: LOCK_RETRY, while: ({ reason }) => reason._tag === 'WouldBlock' }));
        }),
    };
});

const replace = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare: (staged: string, to: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const fs = yield* FileSystem.FileSystem;
    const invalid = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'install', description });
    yield* Effect.forEach(
        pairs.flatMap(([from, to]) => [...Array.fromNullishOr(from), to]).filter((at) => at.length === 0 || at.includes('\0') || basename(resolve(at)) === ''),
        () => Effect.fail(invalid('Expected nonempty install paths below a filesystem root without NUL bytes')),
        { discard: true },
    );
    const targets = Array.getSomes(
        yield* Effect.forEach(
            pairs,
            Effect.fnUntraced(function* ([source, destination]) {
                const to = resolve(destination);
                const from = yield* Option.fromUndefinedOr(source).pipe(
                    Option.map((at) => resolve(at)),
                    Option.map((at) =>
                        fs.realPath(dirname(at)).pipe(
                            Effect.map((directory) => join(directory, basename(at))),
                            Effect.tap(() => fs.makeDirectory(dirname(to), { recursive: true })),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const directory = yield* fs.realPath(dirname(to)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
                return Option.map(Option.fromUndefinedOr(directory), (parent) => ({ from, to: join(parent, basename(to)), directory: parent, destination }));
            }),
        ),
    );
    yield* Effect.forEach(
        targets.filter(({ to }, index) => targets.some((other, at) => Option.exists(other.from, (from) => overlaps(from, to) || overlaps(to, from)) || (index !== at && overlaps(other.to, to)))),
        ({ to }) => Effect.fail(invalid(`Install path overlaps a source or another destination: ${to}`)),
        { discard: true },
    );
    const operations = platform() === 'darwin' || platform() === 'linux' ? yield* native() : undefined;
    const commits = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to, directory, destination }) {
            const retain = yield* Ref.make(false);
            const temporary = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: `.${basename(to)}-` }), (folder) => Effect.when(fs.remove(folder, { recursive: true, force: true }).pipe(Effect.orDie), retain.pipe(Ref.get, Effect.map(Boolean.not))));
            const artifact = join(temporary, basename(to));
            const previous = join(temporary, `${basename(to)}.previous`);
            const preserve = (undo: Effect.Effect<void, PlatformError.PlatformError>, kept: string) => undo.pipe(Effect.catchCause((cause) => Ref.set(retain, true).pipe(Effect.andThen(Effect.die(new Error(`Could not restore ${to}. Previous installation remains at ${kept}`, { cause }))))));
            const vacant = entry(to).pipe(Effect.flatMap((found) => (found === undefined ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            const prepared = yield* from.pipe(
                Option.map((origin) =>
                    (operations?.copy?.(origin, artifact) ?? io('cp', origin, () => cp(origin, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }))).pipe(
                        Effect.uninterruptible,
                        Effect.andThen(prepare(artifact, destination)),
                        Effect.andThen(entry(artifact)),
                        Effect.filterOrFail(Predicate.isNotUndefined, () => invalid(`Prepared install artifact is missing: ${artifact}`)),
                    ),
                ),
                Effect.transposeOption,
            );
            const assertInstalled = entry(to).pipe(Effect.flatMap((found) => (Option.exists(prepared, ({ ino, dev }) => found?.ino === ino && found.dev === dev) ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            return Option.match(prepared, {
                onNone: () =>
                    Effect.acquireRelease(
                        (operations?.create(to, artifact) ?? fs.rename(to, artifact)).pipe(
                            Effect.as(true),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                        ),
                        (removed, exit) => (removed && Exit.isFailure(exit) ? preserve(operations?.create(artifact, to) ?? vacant.pipe(Effect.andThen(fs.rename(artifact, to))), artifact) : Effect.void),
                    ),
                onSome: (stats) =>
                    UndefinedOr.match(operations, {
                        onDefined: ({ create, exchange }) =>
                            Effect.acquireRelease(
                                create(artifact, to).pipe(
                                    Effect.as(assertInstalled.pipe(Effect.andThen(create(to, artifact)), Effect.orDie)),
                                    Effect.catchReason('PlatformError', 'AlreadyExists', () => exchange(artifact, to).pipe(Effect.as(preserve(assertInstalled.pipe(Effect.andThen(exchange(artifact, to))), artifact)))),
                                ),
                                (undo, exit) => (Exit.isFailure(exit) ? undo : Effect.void),
                            ),
                        onUndefined: Effect.fnUntraced(function* () {
                            const installed = yield* entry(to);
                            const replaced = installed?.isFile() === true && stats.isFile();
                            const rollback = replaced ? preserve(assertInstalled.pipe(Effect.andThen(fs.rename(previous, to))), previous) : assertInstalled.pipe(Effect.andThen(fs.rename(to, artifact)), Effect.orDie);
                            yield* replaced
                                ? io('link', to, () => link(to, previous))
                                : Effect.forEach(Array.fromNullishOr(installed), () => Effect.acquireRelease(fs.rename(to, previous), (_, exit) => (Exit.isFailure(exit) ? preserve(vacant.pipe(Effect.andThen(fs.rename(previous, to))), previous) : Effect.void)), { discard: true });
                            yield* Effect.acquireRelease(fs.rename(artifact, to), (_, exit) => (Exit.isFailure(exit) ? rollback : Effect.void));
                        }),
                    }),
            });
        }),
        { concurrency: 'unbounded' },
    );
    yield* Effect.forEach(Array.dedupe(targets.map(({ directory }) => directory)).toSorted(), (directory) => operations?.lock(directory) ?? Effect.void, { discard: true });
    yield* Effect.all(commits, { discard: true });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = Object.assign(replace, {
    files: (root: string) => FileSystem.FileSystem.use((fs) => fs.glob(FILES, { root })).pipe(Effect.map((found) => found.toSorted())),
    stage: Effect.fnUntraced(function* (entries: Iterable<readonly [entry: string, source: string]>) {
        const fs = yield* FileSystem.FileSystem;
        const folder = yield* fs.makeTempDirectoryScoped();
        yield* Effect.forEach(entries, ([at, source]) => Effect.andThen(fs.makeDirectory(dirname(join(folder, at)), { recursive: true }), fs.copyFile(source, join(folder, at))), { concurrency: 'unbounded', discard: true });
        return folder;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
