import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, Effect, FileSystem, Option, Order, Record, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { inferTargets, Options } from '#/targets';
import { readWorkspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, '**/uv.lock', Options, function* (locks, settings, workspace) {
    const fs = yield* FileSystem.FileSystem;
    const paths = yield* Effect.forEach(Array.fromNullishOr(yield* Effect.promise(() => which('uv', { nothrow: true }))), (at) => fs.realPath(at));
    const binary = yield* Effect.forEach(paths, (at) => Effect.map(fs.stat(at), ({ size, mtime }) => `${at} ${size} ${Option.getOrUndefined(mtime)?.valueOf()}`));
    const read = (lock: string) =>
        Effect.map(readWorkspace(workspace.workspaceRoot, lock), (uv) => ({
            sources: uv.sources,
            warnings: uv.warnings,
            members: uv.projects.map((member) => ({ lock, name: member.name, root: member.root, dependencies: member.dependencies, ...inferTargets(uv, member, settings, workspace.platform) })),
        }));
    const pass = yield* workspace.caching<Effect.Success<ReturnType<typeof read>>>({ modules: [import.meta.filename, '#/workspace', '#/targets'], extra: () => Effect.succeed(binary) });
    const workspaces = yield* workspace.forEach(locks, (lock) => pass.recall(lock, read(lock)));
    const members = workspaces.flatMap(([, uv]) => uv.members);
    const roots = new Set(members.map(Struct.get('root')));
    const globs = Array.dedupe(members.flatMap(({ checks }) => Record.values(checks).flatMap(Struct.get('patterns'))));
    const files = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspace.workspaceRoot, globs));
    const populated = new Set(globs.filter((_, index) => Array.isReadonlyArrayNonEmpty(files[index] ?? [])));
    const shallowest = Array.isReadonlyArrayNonEmpty(locks)
        ? Array.min(
              locks,
              Order.mapInput(Order.Number, (lock: string) => ancestorDirectories(lock).length),
          )
        : '';
    yield* Effect.sync(() => workspaces.flatMap(([, { warnings }]) => warnings).forEach((warning) => emitPluginWorkerLog('warn', warning)));
    return members.map(({ lock, name, root, dependencies, checks, patterns, targets }) => {
        const applicable = Record.filter(checks, (check) => !populated.isDisjointFrom(new Set(check.patterns)));
        const folders = Record.isEmptyRecord(applicable) ? [] : Array.fromNullishOr(settings.environmentPath).map((at) => ({ variable: 'NX_WORKSPACE_ROOT', segments: at.split('/') }));
        const commands = root === posix.dirname(shallowest) ? [['uv', 'cache', 'prune']] : [];
        const prunes = commands.length > 0 ? 'Removes the unused entries and cached environments of the uv cache every uv root of the workspace shares with uv cache prune, on the uv root nearest the workspace root alone, and ' : '';
        return [
            lock,
            {
                projects: {
                    [root]: {
                        name,
                        metadata: { technologies: ['python'] },
                        ...('build--uv' in targets && { release: { version: { versionActionsOptions: { lock } } } }),
                        implicitDependencies: dependencies.filter((at) => roots.has(at)).map((at) => `directory:${escapeGlob(at)}`),
                        targets: {
                            ...targets,
                            ...Record.map(applicable, Struct.get('target')),
                            ...(folders.length + commands.length + patterns.length > 0 && {
                                'clean--uv': {
                                    options: { commands, cwd: root },
                                    configurations: { cache: { folders, patterns } },
                                    metadata: { description: `${prunes}under configuration cache empties the folder environmentPath names for the project (its environments and the caches of its checkers and tests) and removes each __pycache__ folder under a project holding no other and the .venv a uv root syncs` },
                                },
                            }),
                        },
                    },
                },
            },
        ];
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
