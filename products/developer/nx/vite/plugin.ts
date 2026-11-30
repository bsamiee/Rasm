import { posix } from 'node:path';
import type { CreateNodes, CreateNodesContext, TargetConfiguration } from '@nx/devkit';
import { getReadyCheckReadyWhen, quoteShellArg } from '@nx/devkit/internal';
import { aggregated, type Anchor, EXECUTORS, extended, inferringFiles, manifested, namedInput, owned, type Pass, tokened } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { read } from '#/config';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({ description: 'outputPath: workspace folder vite build writes to, {projectName} naming the project, absent leaves build.outDir of the config' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Effect.Success<ReturnType<typeof read>>>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor) {
    const root = posix.dirname(file);
    const outDir = UndefinedOr.map(outputPath, (folder) => posix.relative(root, folder));
    const { type, folders, signals, served, loaded, packages, env } = yield* pass.recall(file, read(context.workspaceRoot, file, outDir));
    const stated = yield* manifested(context.workspaceRoot, root);
    const named = namedInput(root, context);
    const needs = {
        options: { cwd: root },
        dependsOn: ['codegen--*', '^codegen--*'],
        inputs: [
            named,
            `^${named}`,
            ...extended(anchor, root)
                .filter(Predicate.not(owned(root)))
                .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
            ...loaded.filter(Predicate.not(owned(root))).map((at) => posix.join('{workspaceRoot}', at)),
            ...Array.fromNullishOr(env.directory).map((at) => ({ fileset: posix.join('{workspaceRoot}', at, '.env*'), includeIgnored: true })),
            { runtime: ['node', '-p', 'Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()', '--', ...env.prefixes].map(quoteShellArg).join(' ') },
            { dependentTasksOutputFiles: '**/*', transitive: true },
            { externalDependencies: Array.dedupe(['vite', ...packages]) },
        ],
    };
    const server = { ...needs, continuous: true };
    const ready = (command: 'serve' | 'preview') => (signals ? { signal: true as const } : getReadyCheckReadyWhen('@nx/vite/ready-check', posix.basename(file), command));
    const build = Record.getSomes<string, TargetConfiguration>({
        vite: Option.map(Option.fromUndefinedOr(folders), (written) => ({
            command: ['vite', 'build', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at, '--emptyOutDir'])].map(quoteShellArg).join(' '),
            ...needs,
            dependsOn: [...needs.dependsOn, '^build--vite'],
            cache: true,
            outputs: written.map(tokened(root)),
            metadata: { description: 'Builds every environment of the Vite config with vite build', help: { command: `${pass.exec} vite build --help`, example: { args: ['--mode', 'production'] } } },
        })),
    });
    const removed = Record.collect(build, (tool) => `build--${tool}`);
    const verbs = {
        build,
        clean: Record.map(build, () => ({
            executor: EXECUTORS.clean,
            options: { targets: removed },
            inputs: ['default', '^default', { externalDependencies: [] }],
            metadata: { description: `Removes the outputs ${removed.join(', ')} declare`, help: { command: `${pass.exec} nx run --help`, example: { options: { targets: removed } } } },
        })),
        ...(served && {
            serve: { vite: { ...server, readyWhen: ready('serve'), command: 'vite', metadata: { description: 'Serves every environment of the Vite config with vite', help: { command: `${pass.exec} vite --help`, example: { args: ['--port', '<port>'] } } } } },
            preview: {
                vite: {
                    ...server,
                    readyWhen: ready('preview'),
                    command: ['vite', 'preview', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at])].map(quoteShellArg).join(' '),
                    dependsOn: removed,
                    metadata: { description: 'Serves the build output of the Vite config with vite preview', help: { command: `${pass.exec} vite preview --help`, example: { args: ['--port', '<port>'] } } },
                },
            },
        }),
    };
    return { projects: { [root]: { root, ...(folders !== undefined && { projectType: type }), metadata: { technologies: ['vite'] }, targets: aggregated(verbs, stated, 'vite', anchor) } } };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = ['**/vite.config.{js,mjs,ts,cjs,mts,cts}', inferringFiles(Options, run, { name: 'vite.hash', modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')] }, (files, { holds }) => Effect.succeed(files.filter((file) => holds(posix.dirname(file)))), inferred)];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
