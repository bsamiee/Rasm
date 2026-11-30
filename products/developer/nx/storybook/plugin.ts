import { dirname, posix } from 'node:path';
import type { CreateNodes, CreateNodesContext } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { getRootTsConfigFileName } from '@nx/js';
import web from '@nx/web/package.json' with { type: 'json' };
import { aggregated, type Anchor, EXECUTORS, extended, inferringFiles, manifested, namedInput, owned, type Pass, tokened, type Verbs } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Option, Predicate, Schema } from 'effect';
import { read } from '#/config';

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Effect.Success<ReturnType<typeof read>>;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.OptionFromOptionalKey(Schema.String) }).annotate({ description: 'outputPath: workspace folder storybook build writes to, {projectName} naming the project, absent writes storybook-static in the project' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const targets = (root: string, { packages, linked, globs, sources }: Resolved, chain: readonly string[], production: boolean, output: Option.Option<string>, exec: string): Verbs => {
    const inputs = [
        ...(production ? ['production', '{workspaceRoot}/{projectRoot}/.storybook/**/*', '^production'] : ['default', '^default']),
        ...[...globs, ...sources.filter(Predicate.not(owned(root)))].map((at) => posix.join('{workspaceRoot}', at)),
        ...chain.map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
        ...(Array.isReadonlyArrayNonEmpty(linked)
            ? [
                  { input: 'default', projects: [...linked] },
                  { input: 'default', projects: [...linked], dependencies: true as const },
              ]
            : []),
        { externalDependencies: Array.dedupe(['storybook', ...packages]) },
    ];
    const written = Option.getOrElse(output, () => posix.join(root, 'storybook-static'));
    const needs = { options: { cwd: root }, dependsOn: ['codegen--*', '^codegen--*'], inputs };
    const built = ['build--storybook'];
    return {
        build: {
            storybook: {
                command: ['storybook', 'build', ...Option.match(output, { onNone: () => [], onSome: (at) => ['--output-dir', posix.relative(root, at)] })].map(quoteShellArg).join(' '),
                ...needs,
                cache: true,
                outputs: [tokened(root)(written), ...['output-dir', 'outputDir', 'o'].map((option) => `{projectRoot}/{options.${option}}`)],
                metadata: { description: 'Builds the static Storybook of the project stories with storybook build', help: { command: `${exec} storybook build --help`, example: { args: ['--test'] } } },
            },
        },
        preview: {
            storybook: {
                executor: `${web.name}:file-server`,
                dependsOn: built,
                continuous: true,
                readyWhen: { signal: true },
                inputs,
                options: { staticFilePath: written },
                metadata: { description: `Serves the static Storybook build--storybook writes with ${web.name}:file-server`, help: { command: `${exec} nx run --help`, example: { options: { port: 4400 } } } },
            },
        },
        serve: {
            storybook: {
                command: 'storybook dev',
                ...needs,
                continuous: true,
                readyWhen: { logMatches: 'Storybook ready!' },
                metadata: { description: 'Serves the project stories with storybook dev', help: { command: `${exec} storybook dev --help`, example: { args: ['--port=<port>'] } } },
            },
        },
        clean: {
            storybook: {
                executor: EXECUTORS.clean,
                options: { targets: built },
                inputs: ['default', '^default', { externalDependencies: [] }],
                metadata: { description: `Removes the outputs ${built.join(', ')} declare`, help: { command: `${exec} nx run --help`, example: { options: { targets: built } } } },
            },
        },
    };
};

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Resolved>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor) {
    const root = dirname(dirname(file));
    const resolved = yield* pass.recall(file, read(context.workspaceRoot, file));
    const stated = yield* manifested(context.workspaceRoot, root);
    const chain = extended(anchor, root).filter((config) => !owned(root)(config) && config !== getRootTsConfigFileName());
    return { projects: { [root]: { root, metadata: { technologies: ['storybook'] }, targets: aggregated(targets(root, resolved, chain, namedInput(root, context) === 'production', outputPath, pass.exec), stated, 'storybook', anchor) } } };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    '**/.storybook/main.{js,ts,jsx,tsx,mjs,mts,mtsx,cjs,cts,ctsx}',
    inferringFiles(Options, run, { name: 'storybook.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')] }, (files, { holds }) => Effect.succeed(files.filter((file) => holds(dirname(dirname(file))))), inferred),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
