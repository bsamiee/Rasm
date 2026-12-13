import { constants, cp, link, lstat, open } from 'node:fs/promises';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { platform } from 'node:process';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Effect, Exit, FileSystem, PlatformError, Ref, Schedule } from 'effect';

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const io = <A>(method: string, pathOrDescriptor: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }) });

const entry = (at: string) => io('lstat', at, () => lstat(at, { bigint: true })).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));

const overlaps = (one: string, other: string): boolean => {
    const between = relative(one, other);
    return !isAbsolute(between) && between !== '..' && !between.startsWith(`..${sep}`);
};

const native = Effect.fnUntraced(function* () {
    const darwin = platform === 'darwin';
    const { DynamicLibrary, getInt32 } = yield* io('import', 'node:ffi', () => import('node:ffi'));
    const library = yield* Effect.acquireDisposable(Effect.try({ try: () => new DynamicLibrary(null), catch: (cause) => systemError({ module: 'FileSystem', method: 'dlopen', cause }) }));
    const errno = library.getFunction(darwin ? '__error' : '__errno_location', { arguments: [], return: 'pointer' });
    const renameMethod = darwin ? 'renameatx_np' : 'renameat2';
    const rename = library.getFunction(renameMethod, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' });
    const cwd = darwin ? DARWIN_AT_FDCWD : LINUX_AT_FDCWD;
    const invoke = (method: string, pathOrDescriptor: string, call: () => number) =>
        Effect.try({
            try: () => {
                const slot = errno();
                if (call() !== 0) {
                    const code = -getInt32(slot);
                    throw Object.assign(new Error(getSystemErrorMessage(code)), { code: getSystemErrorName(code), errno: code });
                }
            },
            catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }),
        });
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

const install = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare: (staged: string, to: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    if (pairs.length === 0) {
        return;
    }
    const fs = yield* FileSystem.FileSystem;
    const invalid = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'install', description });
    if (pairs.flatMap(([from, to]) => (from === undefined ? [to] : [from, to])).some((at) => at.length === 0 || at.includes('\0') || basename(resolve(at)) === '')) {
        return yield* invalid('Expected nonempty install paths below a filesystem root without NUL bytes');
    }
    const resolved = yield* Effect.forEach(
        pairs,
        Effect.fnUntraced(function* ([source, destination]) {
            const to = resolve(destination);
            const parent = dirname(to);
            if (source === undefined) {
                const directory = yield* fs.realPath(parent).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
                return directory === undefined ? undefined : { from: undefined, to: join(directory, basename(to)), directory, destination };
            }
            const from = resolve(source);
            const origin = join(yield* fs.realPath(dirname(from)), basename(from));
            const directory = yield* fs.makeDirectory(parent, { recursive: true }).pipe(Effect.andThen(fs.realPath(parent)));
            return { from: origin, to: join(directory, basename(to)), directory, destination };
        }),
    );
    const targets = resolved.filter((target) => target !== undefined);
    const conflict = targets.find(({ to }, index) => targets.some(({ from, to: destination }, other) => (from !== undefined && (overlaps(from, to) || overlaps(to, from))) || (index !== other && overlaps(destination, to))));
    if (conflict !== undefined) {
        return yield* invalid(`Install path overlaps a source or another destination: ${conflict.to}`);
    }
    const operations = platform === 'darwin' || platform === 'linux' ? yield* native() : undefined;
    const staged = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to, directory, destination }) {
            const retain = yield* Ref.make(false);
            const temporary = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: `.${basename(to)}-` }), (folder) =>
                Effect.when(
                    fs.remove(folder, { recursive: true, force: true }).pipe(Effect.orDie),
                    Effect.map(Ref.get(retain), (keep) => !keep),
                ),
            );
            const artifact = join(temporary, basename(to));
            if (from !== undefined) {
                yield* (operations?.copy?.(from, artifact) ?? io('cp', from, () => cp(from, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }))).pipe(Effect.uninterruptible);
                yield* prepare(artifact, destination);
            }
            return { artifact, to, temporary, retain, retire: from === undefined };
        }),
        { concurrency: 'unbounded' },
    );
    if (operations !== undefined) {
        yield* Effect.forEach(Array.dedupe(targets.map(({ directory }) => directory)).toSorted(), operations.lock, { discard: true });
    }
    yield* Effect.forEach(
        staged,
        Effect.fnUntraced(function* ({ artifact, to, temporary, retain, retire }) {
            const preserve = (undo: Effect.Effect<void, PlatformError.PlatformError>, previous: string) => undo.pipe(Effect.catchCause((cause) => Ref.set(retain, true).pipe(Effect.andThen(Effect.die(new Error(`Could not restore ${to}. Previous installation remains at ${previous}`, { cause }))))));
            const vacant = entry(to).pipe(Effect.flatMap((found) => (found === undefined ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            if (retire) {
                const remove = operations?.create(to, artifact) ?? fs.rename(to, artifact);
                const restore = operations?.create(artifact, to) ?? vacant.pipe(Effect.andThen(fs.rename(artifact, to)));
                yield* Effect.acquireRelease(
                    remove.pipe(
                        Effect.as(true),
                        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                    ),
                    (removed, exit) => (removed && Exit.isFailure(exit) ? preserve(restore, artifact) : Effect.void),
                );
                return;
            }
            const prepared = yield* entry(artifact);
            if (prepared === undefined) {
                return yield* invalid(`Prepared install artifact is missing: ${artifact}`);
            }
            const assertInstalled = entry(to).pipe(Effect.flatMap((found) => (found?.ino === prepared.ino && found.dev === prepared.dev ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            if (operations !== undefined) {
                yield* Effect.acquireRelease(
                    operations.create(artifact, to).pipe(
                        Effect.as(assertInstalled.pipe(Effect.andThen(operations.create(to, artifact)), Effect.orDie)),
                        Effect.catchReason('PlatformError', 'AlreadyExists', () => operations.exchange(artifact, to).pipe(Effect.as(preserve(assertInstalled.pipe(Effect.andThen(operations.exchange(artifact, to))), artifact)))),
                    ),
                    (undo, exit) => (Exit.isFailure(exit) ? undo : Effect.void),
                );
                return;
            }
            const previous = join(temporary, `${basename(artifact)}.previous`);
            const installed = yield* entry(to);
            if (installed?.isFile() === true && prepared.isFile()) {
                yield* io('link', to, () => link(to, previous));
                yield* Effect.acquireRelease(fs.rename(artifact, to), (_, exit) => (Exit.isFailure(exit) ? preserve(assertInstalled.pipe(Effect.andThen(fs.rename(previous, to))), previous) : Effect.void));
                return;
            }
            if (installed !== undefined) {
                yield* Effect.acquireRelease(fs.rename(to, previous), (_, exit) => (Exit.isFailure(exit) ? preserve(vacant.pipe(Effect.andThen(fs.rename(previous, to))), previous) : Effect.void));
            }
            yield* Effect.acquireRelease(fs.rename(artifact, to), (_, exit) => (Exit.isFailure(exit) ? assertInstalled.pipe(Effect.andThen(fs.rename(to, artifact)), Effect.orDie) : Effect.void));
        }),
        { discard: true },
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
