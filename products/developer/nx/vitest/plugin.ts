import { existsSync } from 'node:fs';
import { basename, dirname, join, posix } from 'node:path';
import { env } from 'node:process';
import type { CreateNodes, CreateNodesContext, TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration } from '@nx/devkit/internal';
import { above, type Anchor, child, contains, executors, extended, inferringFiles, manifested, namedInput, type Pass, PLATFORM, projected, templated } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Function, flow, Glob, Option, Record, Schema } from 'effect';
import { ATTACHMENTS, ENVIRONMENT, EXTENSIONS, read, SUITE } from '#/config';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Effect.Success<ReturnType<typeof read>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXECUTORS = executors(plugin.name, collection.executors);

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({ description: 'outputPath: workspace folder a suite writes its reports to, {projectName} naming the project, absent leaves each reporter its own folder' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Resolved>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor) {
    const { suites, triggers, shared } = yield* pass.recall(file, read(anchor, file, outputPath));
    const owner = Array.findFirst(above(dirname(file)), anchor.holds);
    const homeless = Option.filter(owner, (at) => Array.isReadonlyArrayNonEmpty(suites) && !suites.some(({ root }) => root === at));
    const cleared = (root: string): Record<string, TargetConfiguration> =>
        Option.exists(owner, (at) => at === root)
            ? {
                  vitest: {
                      configurations: { cache: { commands: [['vitest', '--clearCache', '--config', basename(file)]], cwd: dirname(file) } },
                      metadata: { description: `Under configuration cache, empties every Vitest cache of ${file} with vitest --clearCache`, help: { command: `${anchor.exec} vitest --help`, example: { args: ['--clearCache'] } } },
                  },
              }
            : {};
    const projects = yield* Effect.forEach(
        suites,
        Effect.fnUntraced(function* ({ root, projects: selected, setup: declared, providers, written, loaded: configs, packages }) {
            const stated = yield* manifested(context.workspaceRoot, root);
            const setup = declared.filter((at) => existsSync(join(context.workspaceRoot, at)));
            const chain = (yield* Effect.forEach([root, ...setup.map(dirname)], (at) => extended(anchor, at))).flat();
            const outside = Record.filter({ ...Record.fromIterableWith(chain, (at) => [at, { json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] }]), ...Record.fromIterableWith([...configs, ...setup], (at) => [at, posix.join('{workspaceRoot}', at)]) }, (_input, at) => !child(root)(at));
            const test = {
                vitest: {
                    executor: EXECUTORS[providers.length > 0 ? 'browser' : 'test'],
                    options: { config: file, projects: selected, ...(outputPath !== undefined && { attachmentsDir: posix.join(outputPath, ATTACHMENTS) }) },
                    dependsOn: ['codegen--*', '^codegen--*'],
                    cache: true,
                    inputs: ['default', `^${namedInput(root, context)}`, ...Object.values(outside), ...triggers, PLATFORM, { env: 'NODE_ENV' }, { externalDependencies: Array.dedupe(['vitest', ...packages]) }, { dependentTasksOutputFiles: '**/*.{js,mjs,cjs,ts,mts,cts,jsx,tsx}', transitive: true }],
                    outputs: Array.dedupe([...Array.fromNullishOr(outputPath), ...written, ...(suites.length === 1 ? shared : [])])
                        .filter((at, index, all) => !Array.remove(all, index).some(flow(contains, Function.apply(at))))
                        .map(templated(root)),
                    metadata: {
                        description: 'Runs every Vitest project of the suite with vitest run, a suite without a browser provider in one run with every other such suite of the configuration the same nx run tests, as a batch holds every other Nx task until it ends',
                        help: { command: `${anchor.exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } },
                    },
                },
            } satisfies Record<string, TargetConfiguration>;
            return projected(root, 'vitest', { test, clean: cleared(root) }, stated, anchor, { ...(providers.length > 0 && { tags: ['host:browser'] }), metadata: { technologies: ['vitest', ...providers] } });
        }),
    );
    const housed = yield* Effect.forEach(Option.toArray(homeless), (root) => Effect.map(manifested(context.workspaceRoot, root), (stated) => projected(root, 'vitest', { clean: cleared(root) }, stated, anchor)));
    return { projects: Record.fromIterableBy([...projects, ...housed], ({ root }) => root) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    `**/{vite,vitest}.config.${EXTENSIONS}`,
    inferringFiles(
        Options,
        run,
        { name: 'vitest.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')], extra: () => Effect.sync(() => [env['NODE_ENV'] ?? ENVIRONMENT.NODE_ENV]), steady: getDaemonClientEnvGeneration },
        (files) => Effect.succeed(files.filter((file) => Glob.match(SUITE, basename(file)) || !files.some((other) => dirname(other) === dirname(file) && Glob.match(SUITE, basename(other))))),
        inferred,
    ),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
