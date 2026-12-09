import { constants, cp } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { platform } from 'node:process';
import { Array, Effect, FileSystem, Option, Record, Result, Schema } from 'effect';
import { evaluate } from '#/worker/evaluate';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM_SWAPS: Record.ReadonlyRecord<string, { readonly library: string; readonly symbol: string; readonly atCwd: number; readonly flag: number }> = {
    darwin: { library: 'libSystem.B.dylib', symbol: 'renameatx_np', atCwd: -2, flag: 2 },
    linux: { library: 'libc.so.6', symbol: 'renameat2', atCwd: -100, flag: 2 },
};

// --- [MODELS] --------------------------------------------------------------------------

const Refused = Schema.Struct({ refused: Schema.Array(Schema.Tuple([Schema.String, Schema.String])) });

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
            return { pair: [at, to] as const, replaced: yield* fs.exists(to) };
        }),
        { concurrency: 'unbounded' },
    );
    const [existing, fresh] = Array.partition(staged, ({ pair, replaced }) => (replaced ? Result.succeed(pair) : Result.fail(pair)));
    const { refused } = yield* Record.get(PLATFORM_SWAPS, platform).pipe(
        Option.filter(() => Array.isReadonlyArrayNonEmpty(existing)),
        Option.match({
            onNone: () => Effect.succeed({ refused: existing }),
            onSome: (swap) => evaluate({ worker: import.meta.resolve('#/delivery/rename-exchange'), reply: Refused, task: { ...swap, pairs: existing } }),
        }),
    );
    yield* Effect.forEach(refused, ([from, to]) => fs.rename(to, `${from}.replaced`), { discard: true });
    yield* Effect.forEach([...refused, ...fresh], ([from, to]) => fs.rename(from, to), { discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
