import { Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ pairs, library, symbol, atCwd, flag }: { readonly pairs: readonly (readonly [from: string, to: string])[]; readonly library: string; readonly symbol: string; readonly atCwd: number; readonly flag: number }) {
    const { DynamicLibrary } = yield* Effect.promise(() => import('node:ffi'));
    const opened = yield* Effect.acquireDisposable(Effect.sync(() => new DynamicLibrary(library)));
    const exchange = opened.getFunction(symbol, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' });
    return { refused: pairs.filter(([from, to]) => exchange(atCwd, from, atCwd, to, flag) !== 0) };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
