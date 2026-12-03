import { findPackageJSON } from 'node:module';
import { join, posix } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { getReadyCheckReadyWhen, hashObject, quoteShellArg } from '@nx/devkit/internal';
import { infer, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, Glob, Option, Record, Struct, UndefinedOr } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import type { evaluate } from '#/worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, load, relativize, findPackages }: Workspace, file: string, outDir: string | undefined) {
    const build = yield* load<typeof evaluate>(file, { outDir, command: 'build' });
    const { page, cache, library, buildable, signals, served, written, env } = build;
    const serve = yield* load<typeof evaluate>(file, { outDir, command: 'serve' }).pipe(Effect.when(Effect.succeed(buildable && !served)), Effect.orElseSucceed(Option.none));
    const loads = [build, ...Option.toArray(serve)];
    const loaded = Array.dedupe(loads.flatMap(Struct.get('loaded')));
    const { packages, installed } = findPackages(file, ['vite'], loaded);
    const folders = Array.dedupe(written.map(relativize));
    return {
        signals,
        loaded,
        packages,
        cache: Option.getOrUndefined(Option.liftPredicate(relativize(cache), isContainedRelativePath)),
        installed: Array.dedupe([...installed, ...loads.map(Struct.get('env')).flatMap(Struct.get('files'))]),
        env: { directory: Option.fromUndefinedOr(env.directory).pipe(Option.map(relativize), Option.filter(isContainedRelativePath), Option.getOrUndefined), prefixes: env.prefixes },
        sources: [...loaded, relativize(page), ...Array.fromNullishOr(findPackageJSON(pathToFileURL(join(workspaceRoot, file)))).map(relativize)],
        ...(buildable && { built: { type: library ? ('library' as const) : ('application' as const), folders: folders.filter((to) => !folders.some((other) => other !== to && ancestorDirectories(to).includes(other))), served: loads.some(Struct.get('served')) } }),
    };
});

const readVariables = ({ env: { prefixes } }: Effect.Success<ReturnType<typeof read>>) => Effect.succeed([hashObject(Record.filter(process.env, (_, name) => name === 'NODE_ENV' || prefixes.some((prefix) => name.startsWith(prefix))))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/vite.config.{js,mjs,ts,cjs,mts,cts}', function* (files, workspace) {
    return yield* workspace.forEach(
        files.filter((file) => workspace.isProject(posix.dirname(file))),
        Effect.fnUntraced(function* (file) {
            const root = posix.dirname(file);
            const outDir = UndefinedOr.map(workspace.options.outputPath, (folder) => posix.relative(root, folder));
            const config = yield* workspace.memoize(file, read(workspace, file, outDir), readVariables);
            const { built, signals, env, cache } = config;
            const needs = {
                options: { cwd: root },
                dependsOn: ['codegen--*', '^codegen--*'],
                inputs: [
                    workspace.input(root),
                    ...(yield* workspace.configInputs(root, config)),
                    ...Array.fromNullishOr(env.directory).map((at) => ({ fileset: posix.join('{workspaceRoot}', at, '.env*'), includeIgnored: true })),
                    { runtime: `node -p ${quoteShellArg('Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()')} -- ${env.prefixes.join(' ')}` },
                    { env: 'NODE_ENV' },
                ],
            };
            const server = (command: 'serve' | 'preview') => ({ ...needs, continuous: true, readyWhen: signals ? { signal: true as const } : getReadyCheckReadyWhen('@nx/vite/ready-check', posix.basename(file), command) });
            const targets = {
                ...(built !== undefined && {
                    'build--vite': {
                        executor: 'nx:run-commands',
                        ...needs,
                        options: { ...needs.options, command: ['vite', 'build', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at, '--emptyOutDir'])] },
                        dependsOn: [...needs.dependsOn, '^build--vite'],
                        cache: true,
                        outputs: built.folders.map((at) => posix.join('{workspaceRoot}', at)),
                        metadata: { description: 'Builds every environment of the Vite config with vite build', help: { command: `${workspace.exec} vite build --help`, example: { args: ['--mode', 'production'] } } },
                    },
                    ...(built.served && {
                        'serve--vite': { ...server('serve'), command: 'vite', metadata: { description: 'Serves every environment of the Vite config with vite', help: { command: `${workspace.exec} vite --help`, example: { args: ['--port', '<port>'] } } } },
                        'preview--vite': {
                            ...server('preview'),
                            executor: 'nx:run-commands',
                            options: { ...needs.options, command: ['vite', 'preview', ...Array.fromNullishOr(outDir).flatMap((at) => ['--outDir', at])] },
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
