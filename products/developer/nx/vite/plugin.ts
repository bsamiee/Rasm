import { globSync } from 'node:fs';
import { join, posix } from 'node:path';
import { env as processEnv } from 'node:process';
import type { CreateNodes, CreateNodesContext, TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, getReadyCheckReadyWhen, hashFile, hashObject } from '@nx/devkit/internal';
import { type Anchor, child, extended, inferringFiles, line, manifested, namedInput, type Pass, projected, templated } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Effect, Glob, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { read } from '#/config';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({ description: 'outputPath: workspace folder vite build writes to, {projectName} naming the project, absent leaves build.outDir of the config' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (file: string, pass: Pass<Effect.Success<ReturnType<typeof read>>>, { outputPath }: typeof Options.Type, context: CreateNodesContext, anchor: Anchor) {
    const root = posix.dirname(file);
    const outDir = UndefinedOr.map(outputPath, (folder) => posix.relative(root, folder));
    const { type, folders, signals, served, loaded, packages, env, cache } = yield* pass.recall(file, read(context.workspaceRoot, file, outDir));
    const stated = yield* manifested(context.workspaceRoot, root);
    const named = namedInput(root, context);
    const needs = {
        options: { cwd: root },
        dependsOn: ['codegen--*', '^codegen--*'],
        inputs: [
            named,
            `^${named}`,
            ...extended(anchor, root)
                .filter(Predicate.not(child(root)))
                .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
            ...loaded.filter(Predicate.not(child(root))).map((at) => posix.join('{workspaceRoot}', at)),
            ...Array.fromNullishOr(env.directory).map((at) => ({ fileset: posix.join('{workspaceRoot}', at, '.env*'), includeIgnored: true })),
            { runtime: line(['node', '-p', 'Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()', '--', ...env.prefixes]) },
            { env: 'NODE_ENV' },
            { dependentTasksOutputFiles: '**/*', transitive: true },
            { externalDependencies: Array.dedupe(['vite', ...packages]) },
        ],
    };
    const server = { ...needs, continuous: true };
    const ready = (command: 'serve' | 'preview') => (signals ? { signal: true as const } : getReadyCheckReadyWhen('@nx/vite/ready-check', posix.basename(file), command));
    const build = Record.getSomes<string, TargetConfiguration>({
        vite: Option.map(Option.fromUndefinedOr(folders), (written) => ({
            command: line(['vite', 'build', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at, '--emptyOutDir'])]),
            ...needs,
            dependsOn: [...needs.dependsOn, '^build--vite'],
            cache: true,
            outputs: written.map(templated(root)),
            metadata: { description: 'Builds every environment of the Vite config with vite build', help: { command: `${anchor.exec} vite build --help`, example: { args: ['--mode', 'production'] } } },
        })),
    });
    const verbs = {
        build,
        clean: Option.match(Option.fromUndefinedOr(cache), {
            onNone: () => ({}),
            onSome: (at) => ({ vite: { configurations: { cache: { patterns: [Glob.escape(at)] } }, metadata: { description: `Under configuration cache, removes ${at}, the cacheDir Vite writes its dependency pre-bundling to` } } }),
        }),
        ...(served && {
            serve: { vite: { ...server, readyWhen: ready('serve'), command: 'vite', metadata: { description: 'Serves every environment of the Vite config with vite', help: { command: `${anchor.exec} vite --help`, example: { args: ['--port', '<port>'] } } } } },
            preview: {
                vite: {
                    ...server,
                    readyWhen: ready('preview'),
                    command: line(['vite', 'preview', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at])]),
                    dependsOn: Record.collect(build, (tool) => `build--${tool}`),
                    metadata: { description: 'Serves the build output of the Vite config with vite preview', help: { command: `${anchor.exec} vite preview --help`, example: { args: ['--port', '<port>'] } } },
                },
            },
        }),
    };
    return { projects: { [root]: projected(root, 'vite', verbs, stated, anchor, folders === undefined ? {} : { projectType: type }) } };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const createNodes: CreateNodes = [
    '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    inferringFiles(
        Options,
        run,
        {
            name: 'vite.hash',
            modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')],
            extra: ({ env: { directory, prefixes } }, root) =>
                Effect.sync(() => {
                    const files = Array.fromNullishOr(directory)
                        .map((folder) => join(root, folder))
                        .flatMap((cwd) =>
                            globSync(['.env', '.env.*'], { cwd })
                                .toSorted()
                                .map((file) => [file, hashFile(join(cwd, file))]),
                        );
                    const exposed = Record.filter(processEnv, (_value, name) => prefixes.some((prefix) => name.startsWith(prefix)));
                    return [hashObject({ files, exposed, node: processEnv['NODE_ENV'] ?? null })];
                }),
            steady: getDaemonClientEnvGeneration,
        },
        (files, { holds }) => Effect.succeed(files.filter((file) => holds(posix.dirname(file)))),
        inferred,
    ),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
