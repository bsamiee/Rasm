import { existsSync } from 'node:fs';
import { basename, dirname, join, posix } from 'node:path';
import type { CreateNodes, CreateNodesContext, TargetConfiguration } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { above, aggregated, type Anchor, below, EXECUTORS, extended, inferringFiles, manifested, namedInput, owned, type Pass, PLATFORM, tokened } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Function, Glob, Option, Record, Schema, String } from 'effect';
import { ATTACHMENTS, EXTENSIONS, read, SUITE } from '#/config';
import plugin from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Effect.Success<ReturnType<typeof read>>;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({ description: 'outputPath: workspace folder a suite writes its reports to, {projectName} naming the project, absent leaves each reporter its own folder' })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Resolved>, { outputPath }: Options, context: CreateNodesContext, anchor: Anchor) {
    const { suites, triggers, shared } = yield* pass.recall(file, read(anchor, file, outputPath));
    const owner = Array.findFirst(above(dirname(file)), anchor.holds);
    const homeless = Option.filter(owner, (at) => Array.isReadonlyArrayNonEmpty(suites) && !suites.some(({ root }) => root === at));
    const manifests = yield* Effect.forEach(suites, ({ root }) => manifested(context.workspaceRoot, root));
    const cleared = (removed: readonly string[], root: string): Record<string, TargetConfiguration> => {
        const clearing = Option.exists(owner, (at) => at === root);
        const described = [...(removed.length > 0 ? [`Removes the outputs ${removed.join(', ')} declare`] : []), ...(clearing ? [`under configuration cache empties every Vitest cache of ${file} with vitest --clearCache`] : [])].join(', and ');
        return {
            vitest: {
                executor: EXECUTORS.clean,
                options: { targets: removed },
                ...(clearing && { configurations: { cache: { commands: [['vitest', '--clearCache', '--config', basename(file)]], cwd: dirname(file) } } }),
                inputs: ['default', '^default', { externalDependencies: ['vitest'] }],
                metadata: { description: String.capitalize(described), help: { command: `${pass.exec} vitest --help`, example: { args: ['--clearCache'] } } },
            },
        };
    };
    const projects = Array.zipWith(suites, manifests, ({ root, projects: selected, setup: declared, providers, written, loaded: configs, packages }, stated) => {
        const setup = declared.filter((at) => existsSync(join(context.workspaceRoot, at)));
        const chain = [root, ...setup.map(dirname)].flatMap((at) => extended(anchor, at));
        const outside = Record.filter({ ...Record.fromIterableWith(chain, (at) => [at, { json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] }]), ...Record.fromIterableWith([...configs, ...setup], (at) => [at, posix.join('{workspaceRoot}', at)]) }, (_input, at) => !owned(root)(at));
        const test = {
            vitest: {
                executor: `${plugin.name}:${providers.length > 0 ? 'browser' : 'test'}`,
                options: { config: file, projects: selected, ...(outputPath !== undefined && { attachmentsDir: posix.join(outputPath, ATTACHMENTS) }) },
                dependsOn: ['codegen--*', '^codegen--*'],
                cache: true,
                inputs: ['default', `^${namedInput(root, context)}`, ...Object.values(outside), ...triggers, PLATFORM, { externalDependencies: Array.dedupe(['vitest', ...packages]) }, { dependentTasksOutputFiles: '**/*.{js,mjs,cjs,ts,mts,cts,jsx,tsx}', transitive: true }],
                outputs: Array.dedupe([...Array.fromNullishOr(outputPath), ...written, ...(suites.length === 1 ? shared : [])])
                    .filter((at, _index, all) => !all.some(Function.flip(below)(at)))
                    .map(tokened(root)),
                metadata: {
                    description: 'Runs every Vitest project of the suite with vitest run, a suite without a browser provider in one run with every other such suite of the configuration the same nx run tests, as a batch holds every other Nx task until it ends',
                    help: { command: `${pass.exec} vitest run --help`, example: { args: ['--reporter', 'verbose'] } },
                },
            },
        } satisfies Record<string, TargetConfiguration>;
        const clean = cleared(
            Record.collect(test, (tool) => `test--${tool}`),
            root,
        );
        return { root, ...(providers.length > 0 && { tags: ['host:browser'] }), metadata: { technologies: ['vitest', ...providers] }, targets: aggregated({ test, clean }, stated, 'vitest', anchor) };
    });
    const housed = yield* Effect.forEach(Option.toArray(homeless), (root) => Effect.map(manifested(context.workspaceRoot, root), (stated) => ({ root, metadata: { technologies: ['vitest'] }, targets: aggregated({ clean: cleared([], root) }, stated, 'vitest', anchor) })));
    return { projects: Record.fromIterableBy([...projects, ...housed], ({ root }) => root) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    `**/vite.config.${EXTENSIONS}`,
    inferringFiles(
        Options,
        run,
        { name: 'vitest.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')] },
        Effect.fnUntraced(function* (matched: readonly string[], { workspaceRoot }: Anchor) {
            const files = Array.dedupe([...matched, ...(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [`**/${SUITE.pattern}`])))]);
            return files.filter((file) => Glob.match(SUITE, basename(file)) || !files.some((other) => dirname(other) === dirname(file) && Glob.match(SUITE, basename(other))));
        }),
        inferred,
    ),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
