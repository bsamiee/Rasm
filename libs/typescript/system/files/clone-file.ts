import type ffi from 'node:ffi';
import type { CopyOptions } from 'node:fs';
import { constants, cp, lstat } from 'node:fs/promises';
import os from 'node:os';
import { getBuiltinModule, platform } from 'node:process';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { systemError } from '@rasm/errors/system-error';
import { Effect } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const CLONE_NOFOLLOW = 1;
const { EEXIST, ENOENT, ENOTSUP, EXDEV } = os.constants.errno;
const FALLBACK = new Set([EEXIST, ENOENT, ENOTSUP, EXDEV]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const cloneFile = Effect.fn('cloneFile')(
    function* (source: string, destination: string, { filter, dereference = false, ...options }: Readonly<Omit<CopyOptions, 'mode' | 'verbatimSymlinks'>> = {}) {
        const fail = systemError({ module: 'FileSystem', method: 'copy', pathOrDescriptor: `${source} -> ${destination}` });
        const native = platform === 'darwin' && !dereference ? yield* Effect.try({ try: () => getBuiltinModule('node:ffi'), catch: fail }) : undefined;
        const select = native === undefined ? filter : yield* cloneFilter(native, filter, fail);
        return yield* Effect.tryPromise({ try: () => cp(source, destination, { ...options, dereference, verbatimSymlinks: !dereference, mode: constants.COPYFILE_FICLONE, filter: select }), catch: fail });
    },
    Effect.scoped,
    Effect.uninterruptible,
);

const cloneFilter = Effect.fnUntraced(function* ({ dlopen, getInt32 }: typeof ffi, filter: CopyOptions['filter'], fail: ReturnType<typeof systemError>) {
    const attempt = <A>(operation: () => A) => Effect.try({ try: operation, catch: fail });
    const { functions } = yield* Effect.acquireDisposable(attempt(() => dlopen(null, { clonefile: { arguments: ['string', 'string', 'uint32'], return: 'int32' }, __error: { return: 'pointer' } })));
    const slot = yield* attempt(functions.__error);
    const needsCopy = (path: string, dest: string) => functions.clonefile(path, dest, CLONE_NOFOLLOW) !== 0 && fallback(getInt32(slot), path, dest);
    return (from: string, to: string) =>
        Promise.resolve(filter?.(from, to) ?? true)
            .then((selected) => (selected ? lstat(from) : undefined))
            .then((info) => info !== undefined && (!info.isFile() || needsCopy(from, to)));
});

const fallback = (errno: number, path: string, dest: string) => FALLBACK.has(errno) || Promise.reject(Object.assign(new Error(getSystemErrorMessage(-errno)), { code: getSystemErrorName(-errno), errno: -errno, syscall: 'clonefile', path, dest }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloneFile };
