import { dirname, posix } from 'node:path';
import type { CreateNodes, CreateNodesContext } from '@nx/devkit';
import web from '@nx/web/package.json' with { type: 'json' };
import { child } from '@rasm/nx/files';
import { type Anchor, extended, inferringFiles, manifested, namedInput, type Pass, projected, templated, type Verbs } from '@rasm/nx/inference';
import { line, run } from '@rasm/nx/runtime';
import { Array, Effect, Option, Predicate, Schema } from 'effect';
import { supportedExtensions } from 'storybook/internal/common';
import storybook from 'storybook/package.json' with { type: 'json' };
import { read } from '#/config';

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Effect.Success<ReturnType<typeof read>>;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const targets = (root: string, { packages, linked, globs, sources }: Resolved, chain: readonly string[], production: boolean, output: Option.Option<string>, exec: string): Verbs => {
    const inputs = [
        ...(production ? ['production', '{workspaceRoot}/{projectRoot}/.storybook/**/*', '^production'] : ['default', '^default']),
        ...[...globs, ...sources.filter(Predicate.not(child(root)))].map((at) => posix.join('{workspaceRoot}', at)),
        ...chain.map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
        ...(Array.isReadonlyArrayNonEmpty(linked)
            ? [
                  { input: 'default', projects: [...linked] },
                  { input: 'default', projects: [...linked], dependencies: true as const },
              ]
            : []),
        { externalDependencies: [...packages] },
    ];
    const written = Option.getOrElse(output, () => posix.join(root, 'storybook-static'));
    const needs = { options: { cwd: root }, dependsOn: ['codegen--*', '^codegen--*'], inputs };
    return {
        build: {
            storybook: {
                command: line([storybook.name, 'build', ...Option.match(output, { onNone: () => [], onSome: (at) => ['--output-dir', posix.relative(root, at)] })]),
                ...needs,
                cache: true,
                outputs: [templated(root)(written), ...['output-dir', 'o'].map((option) => `{projectRoot}/{options.${option}}`)],
                metadata: { description: `Builds the static Storybook of the project stories with ${storybook.name} build`, help: { command: `${exec} ${storybook.name} build --help`, example: { args: ['--test'] } } },
            },
        },
        preview: {
            storybook: {
                executor: `${web.name}:file-server`,
                dependsOn: ['build--storybook'],
                continuous: true,
                readyWhen: { signal: true },
                inputs,
                options: { staticFilePath: written, watch: false, cors: false },
                metadata: { description: `Serves the static Storybook build--storybook writes with ${web.name}:file-server`, help: { command: `${exec} nx run --help`, example: { options: { port: 4400 } } } },
            },
        },
        serve: {
            storybook: {
                command: line([storybook.name, 'dev']),
                ...needs,
                continuous: true,
                readyWhen: { logMatches: 'Storybook ready!' },
                metadata: { description: `Serves the project stories with ${storybook.name} dev`, help: { command: `${exec} ${storybook.name} dev --help`, example: { args: ['--port=<port>'] } } },
            },
        },
    };
};

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Resolved>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor) {
    const root = dirname(dirname(file));
    const resolved = yield* pass.recall(file, read(context.workspaceRoot, file));
    const { stated } = yield* manifested(context.workspaceRoot, root);
    const chain = (yield* extended(anchor, root)).filter(Predicate.not(child(root)));
    return { projects: { [root]: projected(root, storybook.name, targets(root, resolved, chain, namedInput(root, context) === 'production', Option.fromUndefinedOr(outputPath), anchor.exec), stated, anchor) } };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    `**/.storybook/main{${supportedExtensions.join(',')}}`,
    inferringFiles(Options, run, { name: 'storybook.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')], keep: ({ staticFound }: Resolved) => staticFound }, (files, { holds }) => Effect.succeed(files.filter((file) => holds(dirname(dirname(file))))), inferred),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
