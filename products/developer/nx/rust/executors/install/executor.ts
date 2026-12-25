import { basename, join, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, Schema } from 'effect';
import { CargoConfig } from '#/cargo-config';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({ cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }), programs: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Names of the binary targets of the crate' }) }).annotate({
        description: 'Copies the programs the build of a crate wrote into bin of the Cargo install root, replacing each whole',
    }),
    function* ({ cwd, programs }, { root, files, project }) {
        const names = new Set(programs);
        const builtPrograms = files.pipe(
            Effect.map(Array.filter((file) => names.has(basename(file, '.exe')))),
            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: programs.join(' ') }, project.name)),
        );
        const [{ installRoot }, programFiles] = yield* Effect.all([CargoConfig.read(root, cwd), builtPrograms], { concurrency: 'unbounded' });
        yield* install(programFiles.map((file) => [resolve(root, file), join(installRoot, 'bin', basename(file))] as const));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
