import type { dlopen } from 'node:ffi';
import { constants, cp } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { platform } from 'node:process';
import { Worker } from 'node:worker_threads';
import { Effect, FileSystem, Schema, Struct } from 'effect';
import { NxError, request } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const exchange = (open: typeof dlopen, { darwin, pairs }: { readonly darwin: boolean; readonly pairs: readonly (readonly [from: string, to: string])[] }): readonly boolean[] => {
    const [RENAME_SWAP, AT_FDCWD] = [2, -100];
    if (darwin) {
        const { renamex_np: rename } = open(null, { renamex_np: { arguments: ['string', 'string', 'u32'], return: 'i32' } }).functions;
        return pairs.map(([from, to]) => rename(from, to, RENAME_SWAP) === 0);
    }
    const { renameat2: rename } = open(null, { renameat2: { arguments: ['i32', 'string', 'i32', 'string', 'u32'], return: 'i32' } }).functions;
    return pairs.map(([from, to]) => rename(AT_FDCWD, from, AT_FDCWD, to, RENAME_SWAP) === 0);
};

const install = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string, to: string])[], prepare: (staged: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const fs = yield* FileSystem.FileSystem;
    const staged = yield* Effect.forEach(
        pairs,
        Effect.fnUntraced(function* ([from, to]) {
            yield* fs.makeDirectory(dirname(to), { recursive: true });
            const at = join(yield* fs.makeTempDirectoryScoped({ directory: dirname(to), prefix: `.${basename(to)}-` }), basename(to));
            yield* Effect.tryPromise({ try: () => cp(from, at, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }), catch: NxError.of({ _tag: 'Failed', step: 'copy' }, from) });
            yield* prepare(at);
            return { from: at, to, replaced: yield* fs.exists(to) };
        }),
    );
    const replaced = staged.filter(Struct.get('replaced'));
    const source = `import { dlopen } from 'node:ffi'; import { parentPort, workerData } from 'node:worker_threads'; parentPort.postMessage((${exchange.toString()})(dlopen, workerData));`;
    const workerData = { darwin: platform === 'darwin', pairs: replaced.map(({ from, to }) => [from, to] as const) };
    const exchanged =
        platform === 'win32' || replaced.length === 0
            ? []
            : yield* request(
                  Effect.sync(() => new Worker(source, { eval: true, execArgv: ['--disable-warning=ExperimentalWarning'], workerData })),
                  Schema.Array(Schema.Boolean),
                  NxError.of({ _tag: 'Failed', step: 'exchange' }, replaced.map(Struct.get('to')).join(' ')),
              );
    const refused = replaced.filter((_, index) => exchanged[index] !== true);
    yield* Effect.forEach(refused, ({ from, to }) => fs.rename(to, `${from}.replaced`), { discard: true });
    yield* Effect.forEach([...refused, ...staged.filter(({ replaced: held }) => !held)], ({ from, to }) => fs.rename(from, to), { discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
