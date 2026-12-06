import { constants, cp } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import process from 'node:process';
import { isMainThread, parentPort, workerData } from 'node:worker_threads';
import { Array, Cause, Effect, Exit, FileSystem, Match, Schema, Struct } from 'effect';
import { evaluate } from '#/worker';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DARWIN_SWAP = { library: 'libSystem.B.dylib', symbol: 'renameatx_np', atCwd: -2, flag: 2 } as const;
const LINUX_SWAP = { library: 'libc.so.6', symbol: 'renameat2', atCwd: -100, flag: 2 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const SwapPairs = Schema.Array(Schema.Tuple([Schema.String, Schema.String]));
const SwapReply = Schema.Array(Schema.Boolean);

// --- [OPERATIONS] ----------------------------------------------------------------------

const swapPairs = (pairs: readonly (readonly [from: string, to: string])[]) => (pairs.length === 0 ? Effect.succeed(Array.empty<boolean>()) : evaluate.once(new URL(import.meta.url), pairs, 'Atomic install swap worker failed').pipe(Effect.flatMap(Schema.decodeUnknownEffect(SwapReply))));

const install = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string, to: string])[], prepare: (staged: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const fs = yield* FileSystem.FileSystem;
    const staged = yield* Effect.forEach(
        pairs,
        Effect.fnUntraced(function* ([from, to]) {
            yield* fs.makeDirectory(dirname(to), { recursive: true });
            const at = join(yield* fs.makeTempDirectoryScoped({ directory: dirname(to), prefix: `.${basename(to)}-` }), basename(to));
            yield* Effect.tryPromise({
                try: () => cp(from, at, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to stage ${from} at ${at}`),
            });
            yield* prepare(at);
            return { from: at, to, replaced: yield* fs.exists(to) };
        }),
        { concurrency: 'unbounded' },
    );
    const existing = staged.filter(Struct.get('replaced'));
    const swapped = yield* swapPairs(existing.map(({ from, to }) => [from, to] as const));
    const refused = Array.zip(existing, swapped)
        .filter(([, ok]) => !ok)
        .map(([pair]) => pair);
    yield* Effect.forEach(refused, ({ from, to }) => fs.rename(to, `${from}.replaced`), { discard: true });
    yield* Effect.forEach([...refused, ...staged.filter(({ replaced }) => !replaced)], ({ from, to }) => fs.rename(from, to), { discard: true });
}, Effect.scoped);

const executeSwaps = Effect.fnUntraced(function* (raw: unknown) {
    const pairs = yield* Schema.decodeUnknownEffect(SwapPairs)(raw);
    const native = Match.value(process.platform).pipe(
        Match.when('darwin', () => DARWIN_SWAP),
        Match.when('linux', () => LINUX_SWAP),
        Match.orElse(() => undefined),
    );
    if (native === undefined) {
        return pairs.map(() => false);
    }
    const { DynamicLibrary } = yield* Effect.tryPromise({
        try: () => import('node:ffi'),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to load node:ffi'),
    });
    const library = yield* Effect.acquireRelease(
        Effect.try({
            try: () => new DynamicLibrary(native.library),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to open ${native.library}`),
        }),
        (loaded) =>
            Effect.sync(() => {
                loaded.close();
            }),
    );
    const swap = yield* Effect.try({
        try: () => library.getFunction(native.symbol, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' }),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to resolve ${native.symbol} in ${native.library}`),
    });
    return pairs.map(([from, to]) => swap(native.atCwd, from, native.atCwd, to, native.flag) === 0);
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

if (!isMainThread && parentPort !== null) {
    const port = parentPort;
    Effect.runCallback(executeSwaps(workerData), {
        onExit: (exit) => {
            if (Exit.isSuccess(exit)) {
                port.postMessage(exit.value);
                return;
            }
            throw Cause.prettyErrors(exit.cause)[0] ?? new Error(Cause.pretty(exit.cause));
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
