import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { emitPluginWorkerLog } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { spawned } from '@rasm/nx/runtime';
import { Array, Effect, FileSystem, Option, Order, Schema, String, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { Options, targets } from '#/targets';
import { LOCK, located, Metadata, SCHEMA } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const METADATA = ['uv', '--color', 'never', 'workspace', 'metadata', '--frozen', '--preview-features', 'workspace-metadata', '--output-version', SCHEMA, '--quiet'] as const;
const LISTED = ['uv', '--color', 'never', 'workspace', 'list'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const asked = (cwd: string) =>
    Effect.matchEffect(spawned(METADATA, { cwd, env: { UV_PROJECT_ENVIRONMENT: posix.join(LOCK, 'environment') } }), {
        onSuccess: (reply) => Effect.map(Schema.decodeEffect(Metadata)(reply), (metadata) => ({ metadata, refused: Array.empty<string>() })),
        onFailure: (refusal) =>
            Effect.mapBoth(Effect.all([spawned(LISTED, { cwd }), spawned([...LISTED, '--paths'], { cwd })], { concurrency: 'unbounded' }), {
                onFailure: () => refusal,
                onSuccess: ([names, paths]) => ({
                    metadata: { workspace: { path: cwd, id: cwd }, members: Array.zipWith(names.split('\n').filter(String.isNonEmpty), paths.split('\n').filter(String.isNonEmpty), (name, path) => ({ name, path, id: name })), resolution: {} },
                    refused: [refusal.message],
                }),
            }),
    });

const read = Effect.fnUntraced(function* (workspaceRoot: string, lock: string) {
    const { metadata, refused } = yield* asked(join(workspaceRoot, posix.dirname(lock)));
    return { ...(yield* located(workspaceRoot, lock, metadata)), refused: refused.map((refusal) => `${lock} gives uv no workspace metadata, so its members hold no checker, test, or build target until \`uv lock\` rewrites it: ${refusal}`) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/${LOCK}`, Options, function* (locks, settings, workspace) {
    const fs = yield* FileSystem.FileSystem;
    const found = yield* Effect.forEach(Array.fromNullishOr(yield* Effect.promise(() => which('uv', { nothrow: true }))), (at) => fs.realPath(at));
    const stats = yield* Effect.forEach(found, (at) => fs.stat(at));
    const binary = [...found, ...stats.flatMap(({ size, mtime }) => [`${size}`, ...Option.toArray(mtime).map(globalThis.String)])];
    const pass = yield* workspace.caching<Effect.Success<ReturnType<typeof read>>>({ modules: [import.meta.url, import.meta.resolve('#/workspace'), import.meta.resolve('#/targets')], extra: () => Effect.succeed(binary) });
    const models = yield* workspace.forEach(locks, (lock) => pass.recall(lock, read(workspace.workspaceRoot, lock)));
    const members = models.flatMap(([, model]) => model.members);
    const patterns = Array.dedupe(members.flatMap(({ checks }) => checks.flatMap((check) => check.patterns)));
    const listed = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspace.workspaceRoot, patterns));
    const held = patterns.filter((_, index) => Array.isReadonlyArrayNonEmpty(listed[index] ?? []));
    const roots = new Set(members.map(({ root }) => root));
    const owners = members.filter(({ root, workspace: owner }) => root === owner).map(Struct.get('root'));
    const pruning = Option.map(Option.liftPredicate(owners, Array.isArrayNonEmpty), Array.min(Order.mapInput(Order.Number, (root: string) => ancestorDirectories(posix.join(root, LOCK)).length)));
    yield* Effect.forEach(
        models.flatMap(([, { refused }]) => refused),
        (warning) => Effect.sync(() => emitPluginWorkerLog('warn', warning)),
    );
    return members.map((member) => [
        member.lock,
        {
            projects: {
                [member.root]: {
                    name: member.name,
                    metadata: { technologies: ['python'] },
                    ...(member.packaged && { release: { version: { versionActionsOptions: { lock: member.lock } } } }),
                    implicitDependencies: member.linked.filter((root) => root !== member.root && roots.has(root)).map((root) => `directory:${escapeGlob(root)}`),
                    targets: targets({ ...member, checks: member.checks.filter(({ patterns: globs }) => Array.isReadonlyArrayNonEmpty(Array.intersection(globs, held))) }, settings, workspace.platform, Option.contains(pruning, member.root)),
                },
            },
        },
    ]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
