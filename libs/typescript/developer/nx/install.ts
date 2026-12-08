import { constants, cp } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { platform } from 'node:process';
import { Array, Effect, FileSystem, Option, Record, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_SWAPS: Record.ReadonlyRecord<string, { readonly library: string; readonly symbol: string; readonly atCwd: number; readonly flag: number }> = {
    darwin: { library: 'libSystem.B.dylib', symbol: 'renameatx_np', atCwd: -2, flag: 2 },
    linux: { library: 'libc.so.6', symbol: 'renameat2', atCwd: -100, flag: 2 },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const install = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string, to: string])[], prepare: (staged: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const fs = yield* FileSystem.FileSystem;
    const staged = yield* Effect.forEach(
        pairs,
        Effect.fnUntraced(function* ([from, to]) {
            yield* fs.makeDirectory(dirname(to), { recursive: true });
            const at = join(yield* fs.makeTempDirectoryScoped({ directory: dirname(to), prefix: `.${basename(to)}-` }), basename(to));
            yield* Effect.promise(() => cp(from, at, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }));
            yield* prepare(at);
            return { from: at, to, replaced: yield* fs.exists(to) };
        }),
        { concurrency: 'unbounded' },
    );
    const [existing, fresh] = Array.partition(staged, (item) => (item.replaced ? Result.succeed(item) : Result.fail(item)));
    const refused = yield* Record.get(PLATFORM_SWAPS, platform).pipe(
        Option.filter(() => Array.isReadonlyArrayNonEmpty(existing)),
        Option.match({
            onNone: () => Effect.succeed(existing),
            onSome: Effect.fnUntraced(function* ({ library, symbol, atCwd, flag }) {
                const { DynamicLibrary } = yield* Effect.promise(() => import('node:ffi'));
                const opened = yield* Effect.acquireDisposable(Effect.sync(() => new DynamicLibrary(library)));
                const exchange = opened.getFunction(symbol, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' });
                return yield* Effect.filter(existing, ({ from, to }) => Effect.sync(() => exchange(atCwd, from, atCwd, to, flag) !== 0));
            }),
        }),
    );
    yield* Effect.forEach(refused, ({ from, to }) => fs.rename(to, `${from}.replaced`), { discard: true });
    yield* Effect.forEach([...refused, ...fresh], ({ from, to }) => fs.rename(from, to), { discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
