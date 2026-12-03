import { join, posix } from 'node:path';
import process from 'node:process';
import { getReadyCheckReadyWhen, hashFile } from '@nx/devkit/internal';
import { caching, infer } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Effect, Glob, Schema, UndefinedOr } from 'effect';
import { read } from '#/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/vite.config.{js,mjs,ts,cjs,mts,cts}', Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), function* (files, { outputPath }, workspace) {
    const pass = yield* caching<Effect.Success<ReturnType<typeof read>>>({
        modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')],
        extra: ({ env: { files: held, prefixes } }, root) =>
            Effect.sync(() => [
                ...held.flatMap((file) => [file, ...Array.fromNullishOr(hashFile(join(root, file)))]),
                ...Array.cartesian(['NODE_ENV', ...prefixes], Object.entries(process.env))
                    .filter(([prefix, [name]]) => name.startsWith(prefix))
                    .map(([, variable]) => variable.join('='))
                    .toSorted(),
            ]),
    });
    return yield* workspace.forEach(
        files.filter((file) => workspace.holds(posix.dirname(file))),
        Effect.fnUntraced(function* (file) {
            const root = posix.dirname(file);
            const outDir = UndefinedOr.map(outputPath, (folder) => posix.relative(root, folder));
            const { built, signals, loaded, packages, env, cache } = yield* pass.recall(file, read(workspace.workspaceRoot, file, outDir));
            const needs = {
                options: { cwd: root },
                dependsOn: ['codegen--*', '^codegen--*'],
                inputs: [
                    workspace.input(root),
                    `^${workspace.input(root)}`,
                    ...(yield* workspace.compilerOptions(root)),
                    ...loaded.filter((at) => posix.dirname(at) !== root).map((at) => posix.join('{workspaceRoot}', at)),
                    ...Array.fromNullishOr(env.directory).map((at) => ({ fileset: posix.join('{workspaceRoot}', at, '.env*'), includeIgnored: true })),
                    { runtime: line(['node', '-p', 'Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()', '--', ...env.prefixes]) },
                    { env: 'NODE_ENV' },
                    { dependentTasksOutputFiles: '**/*', transitive: true },
                    { externalDependencies: packages },
                ],
            };
            const server = (command: 'serve' | 'preview') => ({ ...needs, continuous: true, readyWhen: signals ? { signal: true as const } : getReadyCheckReadyWhen('@nx/vite/ready-check', posix.basename(file), command) });
            const targets = {
                ...(built !== undefined && {
                    'build--vite': {
                        command: line(['vite', 'build', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at, '--emptyOutDir'])]),
                        ...needs,
                        dependsOn: [...needs.dependsOn, '^build--vite'],
                        cache: true,
                        outputs: built.folders.map((at) => posix.join('{workspaceRoot}', at)),
                        metadata: { description: 'Builds every environment of the Vite config with vite build', help: { command: `${workspace.exec} vite build --help`, example: { args: ['--mode', 'production'] } } },
                    },
                    ...(built.served && {
                        'serve--vite': { ...server('serve'), command: 'vite', metadata: { description: 'Serves every environment of the Vite config with vite', help: { command: `${workspace.exec} vite --help`, example: { args: ['--port', '<port>'] } } } },
                        'preview--vite': {
                            ...server('preview'),
                            command: line(['vite', 'preview', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at])]),
                            dependsOn: ['build--vite'],
                            metadata: { description: 'Serves the build output of the Vite config with vite preview', help: { command: `${workspace.exec} vite preview --help`, example: { args: ['--port', '<port>'] } } },
                        },
                    }),
                }),
                ...(cache !== undefined && { 'clean--vite': { configurations: { cache: { patterns: [Glob.escape(cache)] } }, metadata: { description: `Under configuration cache, removes ${cache}, the cacheDir Vite writes its dependency pre-bundling to` } } }),
            };
            return { projects: { [root]: { ...(built !== undefined && { projectType: built.type }), metadata: { technologies: ['vite'] }, targets } } };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
