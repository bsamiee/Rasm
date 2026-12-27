import { constants, cp, lstat, mkdir, readdir } from 'node:fs/promises';
import os from 'node:os';
import { join } from 'node:path';
import { getBuiltinModule, platform } from 'node:process';
import { getSystemErrorName } from 'node:util';
import { Effect, type PlatformError } from 'effect';
import { systemError } from '#/system-error';

// --- [VALUES] --------------------------------------------------------------------------

const CLONE_NOFOLLOW = 1;
const { EEXIST, EXDEV, ENOTSUP } = os.constants.errno;

// --- [OPERATIONS] ----------------------------------------------------------------------

const cloneFile = Effect.fnUntraced(function* (source: string, destination: string, { recursive = false, dereference = false, filter }: { readonly recursive?: boolean; readonly dereference?: boolean; readonly filter?: (path: string) => boolean } = {}) {
    const ffi = platform === 'darwin' && !(recursive && dereference) ? getBuiltinModule('node:ffi') : undefined;
    const native =
        ffi === undefined
            ? undefined
            : yield* Effect.acquireDisposable(Effect.sync(() => ffi.dlopen('/usr/lib/libSystem.B.dylib', { clonefile: { arguments: ['string', 'string', 'uint32'], return: 'int32' }, __error: { arguments: [], return: 'pointer' } }))).pipe(
                  Effect.map(({ functions }) => {
                      const slot = functions.__error();
                      return (from: string, to: string) => (functions.clonefile(from, to, dereference ? 0 : CLONE_NOFOLLOW) === 0 ? 0 : ffi.getInt32(slot));
                  }),
              );
    const copy = (from: string, to: string): Effect.Effect<void, PlatformError.PlatformError> => {
        const details = { module: 'FileSystem', method: 'copyFile', pathOrDescriptor: `${from} -> ${to}` } as const;
        const run = <A>(operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: systemError(details) });
        const fallback = run(() => cp(from, to, { recursive, dereference, verbatimSymlinks: !dereference, mode: constants.COPYFILE_FICLONE, ...(native === undefined && filter !== undefined && { filter }) }));
        const clone = Effect.gen(function* () {
            const errno = native?.(from, to);
            return yield* errno === undefined || errno === EEXIST || errno === EXDEV || errno === ENOTSUP ? fallback : cloneResult(errno, details);
        });
        return native !== undefined && recursive && filter !== undefined
            ? Effect.gen(function* () {
                  const info = yield* run(() => lstat(from));
                  return yield* info.isDirectory()
                      ? run(() => mkdir(to, { recursive: true })).pipe(
                            Effect.andThen(run(() => readdir(from))),
                            Effect.flatMap((entries) =>
                                Effect.forEach(
                                    entries.filter((entry) => filter(join(from, entry))),
                                    (entry) => copy(join(from, entry), join(to, entry)),
                                    { concurrency: 'unbounded', discard: true },
                                ),
                            ),
                        )
                      : clone;
              })
            : clone;
    };
    return yield* native !== undefined && filter?.(source) === false ? Effect.void : copy(source, destination);
}, Effect.scoped);

const cloneResult = (errno: number, details: Parameters<typeof systemError>[0]) => (errno === 0 ? Effect.void : Effect.fail(systemError({ ...details, code: getSystemErrorName(-errno) })(new Error(`clonefile failed with errno ${errno}`))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloneFile };
