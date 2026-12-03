import { basename, dirname, parse, posix } from 'node:path';
import { env } from 'node:process';
import { infer, PLATFORM } from '@rasm/nx/inference';
import { Array, Effect, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { read } from '#/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}', Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), function* (files, { outputPath }, workspace) {
    const attachmentsDir = UndefinedOr.map(outputPath, (folder) => posix.join(folder, 'attachments'));
    const pass = yield* workspace.caching<Effect.Success<ReturnType<typeof read>>>({ modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')], extra: () => Effect.sync(() => Array.fromNullishOr(env['NODE_ENV'])) });
    return yield* workspace.forEach(
        files.filter((file) => parse(file).name === 'vitest.config' || !files.some((other) => dirname(other) === dirname(file) && parse(other).name === 'vitest.config')),
        Effect.fnUntraced(function* (file) {
            const { suites } = yield* pass.recall(file, read(workspace.workspaceRoot, workspace.holds, file, outputPath, attachmentsDir));
            const tested = yield* Effect.forEach(
                suites,
                Effect.fnUntraced(function* ({ root, projects, providers, folders, loaded, packages, outputs }) {
                    const target = {
                        ...(providers.length > 0 && { executor: 'browser' }),
                        options: { config: file, projects, ...(attachmentsDir !== undefined && { attachmentsDir }) },
                        dependsOn: ['codegen--*', '^codegen--*'],
                        cache: true,
                        inputs: ['default', `^${workspace.input(root)}`, ...(yield* workspace.configInputs(root, loaded, folders)), PLATFORM, { env: 'NODE_ENV' }, { externalDependencies: Array.dedupe(['vitest', ...packages]) }, { dependentTasksOutputFiles: '**/*', transitive: true }],
                        outputs,
                        metadata: {
                            description: 'Runs every Vitest project of the suite with vitest run, a suite without a browser provider in one run with every other such suite of the configuration the same nx run tests, as a batch holds every other Nx task until it ends',
                            help: { command: `${workspace.exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } },
                        },
                    };
                    return { root, ...(providers.length > 0 && { tags: ['host:browser'] }), metadata: { technologies: ['vitest', ...providers] }, targets: { 'test--vitest': target } };
                }),
            );
            const clean = {
                configurations: { cache: { commands: [['vitest', '--clearCache', '--config', basename(file)]], cwd: dirname(file) } },
                metadata: { description: `Under configuration cache, empties every Vitest cache of ${file} with vitest --clearCache`, help: { command: `${workspace.exec} vitest --help`, example: { args: ['--clearCache'] } } },
            };
            const owner = Option.filter(Array.findFirst(ancestorDirectories(file), workspace.holds), () => suites.length > 0);
            const cleaned = Option.toArray(owner).map((root) => ({ root, metadata: { technologies: ['vitest'] }, targets: { 'clean--vitest': clean } }));
            return { projects: Record.union(Record.fromIterableBy(tested, Struct.get('root')), Record.fromIterableBy(cleaned, Struct.get('root')), (suite, { targets }) => ({ ...suite, targets: { ...suite.targets, ...targets } })) };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
