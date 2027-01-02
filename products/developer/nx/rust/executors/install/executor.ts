import { basename, dirname, join, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, Schema, UndefinedOr } from 'effect';
import { CargoConfig } from '#/cargo-config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({
        cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
        outputPath: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Folder relative to the Nx workspace root that takes each program in place of the install root, named by its target triple' }),
        programs: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Names of the binary targets of the crate' }),
    }).annotate({ description: 'Copies the programs the build of a crate wrote into bin of the Cargo install root or a folder of release files, replacing each whole' }),
    function* ({ cwd, outputPath, programs }, { root, files, project }) {
        const names = new Set(programs);
        const builtPrograms = files.pipe(
            Effect.map(Array.filter((file) => names.has(basename(file, '.exe')))),
            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: programs.join(' ') }, project.name)),
        );
        const [{ installRoot }, programFiles] = yield* Effect.all([CargoConfig.read(root, cwd), builtPrograms], { concurrency: 'unbounded' });
        const place = UndefinedOr.match(outputPath, {
            onUndefined: () => (file: string) => join(installRoot, 'bin', basename(file)),
            onDefined: (folder) => (file: string) => {
                const program = basename(file, '.exe');
                return resolve(root, folder, `${program}-${basename(dirname(dirname(file)))}${basename(file).slice(program.length)}`);
            },
        });
        yield* install(programFiles.map((file) => [resolve(root, file), place(file)] as const));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
