import type ffi from 'node:ffi';
import type { BigIntStats, CopyOptions } from 'node:fs';
import { constants, cp, lstat, mkdtempDisposable, readlink, rename } from 'node:fs/promises';
import os from 'node:os';
import { basename, dirname, format, isAbsolute, join, parse } from 'node:path';
import { getBuiltinModule, platform } from 'node:process';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemError } from '@rasm/errors/system-error';
import { Effect, Function, PlatformError, Predicate, Record, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const CLONE_NOFOLLOW = 1;
const { EEXIST, EINVAL, ENOENT, ENOTSUP, EXDEV } = os.constants.errno;
const FALLBACK = new Set([EEXIST, ENOENT, ENOTSUP, EXDEV]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const cloneFile = Effect.fn('cloneFile')(
    function* (source: string, destination: string, { filter, dereference = false, force = true, recursive, preserveTimestamps, errorOnExist }: Readonly<Omit<CopyOptions, 'mode' | 'verbatimSymlinks'>> = {}) {
        const fail = systemError({ module: 'FileSystem', method: 'copy', pathOrDescriptor: `${source} -> ${destination}` });
        const native = platform === 'darwin' && !dereference ? yield* Effect.try({ try: () => getBuiltinModule('node:ffi'), catch: fail }) : undefined;
        const flags = { ...Record.filter({ recursive, preserveTimestamps, errorOnExist }, Predicate.isNotUndefined), force, dereference, verbatimSymlinks: !dereference, mode: constants.COPYFILE_FICLONE | constants.COPYFILE_EXCL };
        const direct = filter === undefined && recursive === true ? (path: string, dest: string) => cp(path, dest, flags).then(Function.constFalse) : Function.constTrue;
        const fresh = native === undefined ? direct : yield* clone(native, fail);
        const run = Effect.runPromiseWith(yield* Effect.context<never>());
        const select = (path: string, dest: string) => entry(dest).then((target) => UndefinedOr.match(target, { onUndefined: () => fresh(path, dest), onDefined: (file) => (file.isDirectory() ? true : run(replace(path, dest, file, flags, fail))) }));
        const entries = filter === undefined ? select : (path: string, dest: string) => Promise.resolve(filter(path, dest)).then((accepted) => (accepted ? select(path, dest) : false));
        return yield* Effect.tryPromise({ try: () => cp(source, destination, { ...flags, filter: entries }), catch: (error) => (PlatformError.isPlatformError(error) ? error : fail(error)) });
    },
    Effect.scoped,
    Effect.uninterruptible,
);

const entry = (path: string) => lstat(path, { bigint: true }).catch((error: unknown) => (Predicate.hasProperty(error, 'code') && error.code === 'ENOENT' ? undefined : Promise.reject(Error.isError(error) ? error : new Error(path, { cause: error }))));

const sameFile = (a: BigIntStats, b: BigIntStats) => a.ino === b.ino && a.dev === b.dev;

const replace = Effect.fnUntraced(function* (path: string, dest: string, target: BigIntStats, flags: CopyOptions, fail: ReturnType<typeof systemError>) {
    const io = <A>(operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: fail });
    const source = yield* io(() => lstat(path, { bigint: true }));
    const follow = (at: string, visited: readonly BigIntStats[]): Effect.Effect<void, PlatformError.PlatformError> =>
        Effect.gen(function* () {
            const link = yield* io(() => readlink(at));
            const next = isAbsolute(link) ? link : format({ ...parse(at), base: link });
            const file = yield* io(() => entry(next));
            yield* file !== undefined && sameFile(file, target) ? fail(failure(EINVAL, path, dest)) : Effect.void;
            yield* file !== undefined && file.isSymbolicLink() && !visited.some((seen) => sameFile(seen, file)) ? follow(next, [...visited, file]) : Effect.void;
        });
    const install = Effect.gen(function* () {
        yield* source.isSymbolicLink() ? follow(path, [source]) : Effect.void;
        const directory = yield* Effect.acquireDisposable(io(() => mkdtempDisposable(join(dirname(dest), '.clone-'))));
        const staged = join(directory.path, basename(dest));
        yield* io(() => cp(path, staged, { ...flags, recursive: false }));
        yield* io(() => rename(staged, dest));
        return false;
    });
    const conflict = flags.errorOnExist === true ? fail(failure(EEXIST, path, dest)) : Effect.succeed(false);
    const copy = flags.force === true ? install : conflict;
    return yield* source.isDirectory() || sameFile(source, target) ? Effect.succeed(true) : copy;
}, Effect.scoped);

const clone = Effect.fnUntraced(function* ({ dlopen, getInt32 }: typeof ffi, fail: ReturnType<typeof systemError>) {
    const attempt = <A>(operation: () => A) => Effect.try({ try: operation, catch: fail });
    const { functions } = yield* Effect.acquireDisposable(attempt(() => dlopen(null, { clonefile: { arguments: ['string', 'string', 'uint32'], return: 'int32' }, __error: { return: 'pointer' } })));
    const slot = yield* attempt(functions.__error);
    const fallback = (errno: number, path: string, dest: string) => (FALLBACK.has(errno) ? true : Promise.reject(failure(errno, path, dest, 'clonefile')));
    const copy = (path: string, dest: string) => (functions.clonefile(path, dest, CLONE_NOFOLLOW) === 0 ? false : fallback(getInt32(slot), path, dest));
    return (path: string, dest: string) => lstat(path).then((file) => (file.isFile() ? copy(path, dest) : true));
});

const failure = (errno: number, path: string, dest: string, syscall = 'cp') => Object.assign(new Error(getSystemErrorMessage(-errno)), { code: getSystemErrorName(-errno), errno: -errno, syscall, path, dest });

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloneFile };
