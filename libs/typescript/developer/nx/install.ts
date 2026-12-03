import type { dlopen } from 'node:ffi';
import { constants, cp } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { execPath } from 'node:process';
import { Effect, FileSystem, Struct } from 'effect';
import { spawn } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const exchange = (open: typeof dlopen, darwin: boolean, from: string, to: string) => {
    const [RENAME_SWAP, AT_FDCWD] = [2, darwin ? -2 : -100];
    return open(null).lib.getFunction(darwin ? 'renameatx_np' : 'renameat2', { arguments: ['i32', 'string', 'i32', 'string', 'u32'], return: 'i32' })(AT_FDCWD, from, AT_FDCWD, to, RENAME_SWAP);
};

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
    );
    const source = `import { dlopen } from 'node:ffi'; process.exitCode = (${exchange.toString()})(dlopen, process.platform === 'darwin', ...process.argv.slice(1));`;
    const [, refused] = yield* Effect.partition(staged.filter(Struct.get('replaced')), (pair) => Effect.mapError(spawn([execPath, '--disable-warning=ExperimentalWarning', '--input-type=module', '--eval', source, pair.from, pair.to]), () => pair));
    yield* Effect.forEach(refused, ({ from, to }) => fs.rename(to, `${from}.replaced`), { discard: true });
    yield* Effect.forEach([...refused, ...staged.filter(({ replaced }) => !replaced)], ({ from, to }) => fs.rename(from, to), { discard: true });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
