import type { BigIntStats, CopyOptions } from 'node:fs';
import { constants, cp, type DisposableTempDir, lstat, mkdtempDisposable, readlink, realpath, rename, stat } from 'node:fs/promises';
import os from 'node:os';
import { basename, dirname, format, isAbsolute, join, parse, relative, sep } from 'node:path';
import { getBuiltinModule } from 'node:process';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemError } from '@rasm/errors/system-error';
import { Effect, PlatformError, Predicate, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const CLONE_NOFOLLOW = 1;
const { EEXIST, EINVAL, ENOENT, ENOTDIR, ENOTSUP, EXDEV } = os.constants.errno;
const FALLBACK = new Set([EEXIST, ENOENT, ENOTSUP, EXDEV]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const cloneFile = Effect.fn('cloneFile')(
    function* (source: string, destination: string, { filter, dereference = false, force = true, ...options }: Readonly<Omit<CopyOptions, 'mode' | 'verbatimSymlinks'>> = {}) {
        const fail = systemError({ module: 'FileSystem', method: 'copy', pathOrDescriptor: `${source} -> ${destination}` });
        const attempt = <A>(operation: () => A) => Effect.try({ try: operation, catch: fail });
        const io = <A>(operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (error) => (PlatformError.isPlatformError(error) ? error : fail(error)) });
        const include = (path: string, dest: string) => Promise.resolve(filter?.(path, dest) ?? true);
        const transfer = Effect.gen(function* () {
            const directory = source.endsWith(sep);
            const [from, to] = yield* io(() => Promise.all([dereference || directory ? realpath(source) : physical(source), physical(destination, true)]));
            const [root, origin] = yield* io(() => Promise.all([entry(to), directory || destination.endsWith(sep) ? lstat(from) : undefined]));
            yield* origin !== undefined && (!origin.isDirectory() || root?.isDirectory() === false) ? Effect.fail(fail(failure(ENOTDIR, source, destination))) : Effect.void;
            const native = os.type() === 'Darwin' && !dereference ? yield* attempt(() => getBuiltinModule('node:ffi')) : undefined;
            const clone =
                native === undefined
                    ? undefined
                    : yield* Effect.acquireDisposable(attempt(() => native.dlopen(null, { clonefile: { arguments: ['string', 'string', 'uint32'], return: 'int32' }, __error: { return: 'pointer' } }))).pipe(
                          Effect.flatMap(({ functions }) =>
                              attempt(() => {
                                  const slot = functions.__error();
                                  const fallback = (errno: number, path: string, dest: string) => (FALLBACK.has(errno) ? true : Promise.reject(failure(errno, path, dest, 'clonefile')));
                                  const copy = (path: string, dest: string) => (functions.clonefile(path, dest, CLONE_NOFOLLOW) === 0 ? false : fallback(native.getInt32(slot), path, dest));
                                  return (path: string, dest: string) => lstat(path).then((file) => (file.isFile() ? copy(path, dest) : true));
                              }),
                          ),
                      );
            const flags = {
                ...Struct.omit(
                    options,
                    Struct.keys(options).filter((key) => options[key] === undefined),
                ),
                force,
                dereference,
                filter: clone,
                verbatimSymlinks: !dereference,
                mode: constants.COPYFILE_FICLONE | constants.COPYFILE_EXCL,
            };
            const visit = (path: string, dest: string, target?: BigIntStats) => UndefinedOr.match(target, { onUndefined: () => clone?.(path, dest) ?? true, onDefined: (file) => (file.isDirectory() ? true : replace(path, dest, file, flags)) });
            const entries = (path: string, dest: string) => {
                const base = relative(from, path);
                const child = (dir: string) => (dir.endsWith(sep) ? dir + base : format({ dir, base }));
                const input = child(source);
                const select = () =>
                    Promise.all([entry(dest), dereference ? realpath(path) : path]).then(([target, actual]) => {
                        const contains = (candidate: string) => candidate.startsWith(join(actual, sep));
                        return actual !== path && (contains(path) || contains(dest)) ? Promise.reject(failure(EINVAL, input, dest)) : visit(input, dest, target);
                    });
                return path === from ? visit(source, dest, root) : include(input, child(destination)).then((included) => (included ? select() : false));
            };
            const direct = root === undefined && filter === undefined && force && !dereference;
            yield* io(() => cp(from, to, { ...flags, filter: direct ? clone : entries }));
        });
        yield* filter === undefined || (yield* io(() => include(source, destination))) ? transfer : Effect.void;
    },
    Effect.scoped,
    Effect.uninterruptible,
);

const failure = (errno: number, path: string, dest: string, syscall = 'cp') => Object.assign(new Error(getSystemErrorMessage(-errno)), { code: getSystemErrorName(-errno), errno: -errno, syscall, path, dest });
const missing = (error: unknown) => Predicate.hasProperty(error, 'code') && error.code === 'ENOENT';
const reject = (cause: unknown) => Promise.reject(Error.isError(cause) ? cause : new Error(undefined, { cause }));
const sameFile = (a: BigIntStats, b: BigIntStats) => a.ino === b.ino && a.dev === b.dev;
const entry = (path: string) => lstat(path, { bigint: true }).catch((error: unknown) => (missing(error) ? undefined : reject(error)));

const physical = (path: string, allowMissing = false): Promise<string> => {
    const parent = dirname(path);
    const directory = realpath(parent).catch((error: unknown) => (allowMissing && parent !== path && missing(error) ? physical(parent, true) : reject(error)));
    return directory.then((dir) => (path === '' ? path : join(dir, basename(path))));
};

const replace = (path: string, dest: string, target: BigIntStats, flags: CopyOptions) => {
    const invalid = () => Promise.reject(failure(EINVAL, path, dest));
    const follow = (at: string, seen: readonly BigIntStats[] = []): Promise<void> => {
        const { dir, root } = parse(at);
        const parent = target.isSymbolicLink() && dir !== root ? follow(dir, seen) : Promise.resolve();
        const link = (file: BigIntStats) => (file.isSymbolicLink() && !seen.some((prior) => sameFile(prior, file)) ? readlink(at).then((base) => follow(isAbsolute(base) ? base : format({ dir, base }), [...seen, file])) : undefined);
        return parent.then(() => entry(at)).then(UndefinedOr.map((file: BigIntStats) => (sameFile(file, target) ? invalid() : link(file))));
    };
    const stage = (folder: DisposableTempDir) => {
        const staged = join(folder.path, basename(dest));
        const copy = Promise.try(() => cp(path, staged, { ...flags, recursive: false }));
        const discard = (cause: unknown) =>
            folder
                .remove()
                .catch((error: unknown) => reject(new SuppressedError(error, cause, folder.path)))
                .then(() => reject(cause));
        return copy
            .then(() => rename(staged, dest))
            .catch(discard)
            .then(() => folder.remove())
            .then(() => false);
    };
    const install = () => mkdtempDisposable(join(dirname(dest), '.clone-')).then(stage);
    const write = (source: BigIntStats) => {
        const overwrite = () => (source.isSymbolicLink() || target.isSymbolicLink() ? follow(path).then(install) : install());
        const conflict = () => (flags.errorOnExist === true ? Promise.reject(failure(EEXIST, path, dest)) : false);
        return source.isDirectory() || sameFile(source, target) ? invalid() : (flags.force === true ? overwrite : conflict)();
    };
    return (flags.dereference === true ? stat(path, { bigint: true }) : lstat(path, { bigint: true })).then(write);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloneFile };
