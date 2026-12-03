import { existsSync } from 'node:fs';
import { basename, dirname, join, parse, posix } from 'node:path';
import { env } from 'node:process';
import type { CreateNodes } from '@nx/devkit';
import { getDaemonClientEnvGeneration } from '@nx/devkit/internal';
import { executors, extended, inferringFiles, namedInput, type Pass, PLATFORM, projected, templated } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { read } from '#/config';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    '**/{vite,vitest}.config.{js,mjs,ts,cjs,mts,cts}',
    inferringFiles(
        Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }),
        run,
        { name: 'vitest.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')], extra: () => Effect.sync(() => Array.fromNullishOr(env['NODE_ENV'])), steady: getDaemonClientEnvGeneration },
        (files) => Effect.succeed(files.filter((file) => parse(file).name === 'vitest.config' || !files.some((other) => dirname(other) === dirname(file) && parse(other).name === 'vitest.config'))),
        Effect.fnUntraced(function* (file, pass: Pass<Effect.Success<ReturnType<typeof read>>>, { outputPath }, context, anchor) {
            const attachmentsDir = UndefinedOr.map(outputPath, (folder) => posix.join(folder, 'attachments'));
            const { suites, triggers, shared } = yield* pass.recall(file, read(anchor, file, attachmentsDir));
            const owner = Array.findFirst(ancestorDirectories(file), anchor.holds);
            const clean = {
                vitest: {
                    configurations: { cache: { commands: [['vitest', '--clearCache', '--config', basename(file)]], cwd: dirname(file) } },
                    metadata: { description: `Under configuration cache, empties every Vitest cache of ${file} with vitest --clearCache`, help: { command: `${anchor.exec} vitest --help`, example: { args: ['--clearCache'] } } },
                },
            };
            const nodes = yield* Effect.forEach(
                suites,
                Effect.fnUntraced(function* ({ root, projects, setup: declared, providers, written, loaded, packages }) {
                    const setup = declared.filter((at) => existsSync(join(context.workspaceRoot, at)));
                    const folders = Array.dedupe([...Array.fromNullishOr(outputPath), ...written, ...(suites.length === 1 ? shared : [])]);
                    const test = {
                        vitest: {
                            executor: executors(plugin.name, collection.executors)[providers.length > 0 ? 'browser' : 'test'],
                            options: { config: file, projects, ...(attachmentsDir !== undefined && { attachmentsDir }) },
                            dependsOn: ['codegen--*', '^codegen--*'],
                            cache: true,
                            inputs: [
                                'default',
                                `^${namedInput(root, context)}`,
                                ...(yield* extended(anchor, root, [root, ...setup.map(dirname)])),
                                ...Array.dedupe([...loaded, ...setup]).map((at) => posix.join('{workspaceRoot}', at)),
                                ...triggers,
                                PLATFORM,
                                { env: 'NODE_ENV' },
                                { externalDependencies: Array.dedupe(['vitest', ...packages]) },
                                { dependentTasksOutputFiles: '**/*', transitive: true },
                            ],
                            outputs: folders.filter((at) => Array.isReadonlyArrayEmpty(Array.intersection(folders, ancestorDirectories(at)))).map(templated(root)),
                            metadata: {
                                description: 'Runs every Vitest project of the suite with vitest run, a suite without a browser provider in one run with every other such suite of the configuration the same nx run tests, as a batch holds every other Nx task until it ends',
                                help: { command: `${anchor.exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } },
                            },
                        },
                    };
                    return projected(root, 'vitest', { test, ...(Option.contains(owner, root) && { clean }) }, anchor, { ...(providers.length > 0 && { tags: ['host:browser'] }), metadata: { technologies: ['vitest', ...providers] } });
                }),
            );
            const housed = Option.toArray(owner).filter((at) => suites.length > 0 && !suites.some(({ root }) => root === at));
            return { projects: Record.fromIterableBy([...nodes, ...housed.map((root) => projected(root, 'vitest', { clean }, anchor))], Struct.get('root')) };
        }),
    ),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
