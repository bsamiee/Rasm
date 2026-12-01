import { join, posix } from 'node:path';
import { arch, env, platform } from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { type Anchor, anchored, caching, inferring, linking, manifested } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, type Cause, Effect, FileSystem, Function, type PlatformError, Record, Struct } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import { edges, grouped, memberProject, Options } from '#/targets';
import { type Entry, evaluated, findVersion, MANIFEST, PRESETS, watched } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const treeProjects = Effect.fnUntraced(function* (entry: Entry, settings: Options, context: CreateNodesContext, anchor: Anchor) {
    const fs = yield* FileSystem.FileSystem;
    const groups = grouped(entry).map((rows) => ({ ...Struct.pick(Array.headNonEmpty(rows).member, ['name', 'root']), rows }));
    const rooted = groups.some(({ root }) => root === entry.tree) ? groups : [...groups, { name: entry.name, root: entry.tree, rows: [] }];
    const projects = yield* Effect.forEach(rooted, ({ name, root, rows }) => {
        const versioned = rows.some(({ member, configuration }) => member.packed && configuration.package !== undefined) ? Effect.flatMap(fs.readFileString(join(context.workspaceRoot, root, MANIFEST)), (text) => Effect.isSuccess(findVersion(text, posix.join(root, MANIFEST)))) : Effect.succeed(false);
        return Effect.zipWith(manifested(context.workspaceRoot, root), versioned, (declared, released) => memberProject(entry, { name, root }, rows, settings, declared, released, context, anchor));
    });
    return Record.fromIterableWith(Array.getSomes(projects), (project) => [project.root, project] as const);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    `**/${PRESETS}`,
    inferring(Options, run, function* (matched, settings, context) {
        const { workspaceRoot } = context;
        const fs = yield* FileSystem.FileSystem;
        const anchor = anchored(workspaceRoot);
        const trees = yield* Effect.filter(matched, (file) => fs.exists(join(workspaceRoot, posix.dirname(file), MANIFEST)), { concurrency: 'unbounded' });
        const pass = yield* caching<Entry, PlatformError.PlatformError | Cause.UnknownError>({
            name: 'cmake.hash',
            modules: [import.meta.resolve('#/workspace')],
            depth: 2,
            extra: (entry) =>
                Effect.zipWith(Array.match(entry.globbed, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [...globs])) }), Effect.provideService(watched(workspaceRoot, entry), FileSystem.FileSystem, fs), (listed, replies) => [
                    platform,
                    arch,
                    ...['CMAKE_SYSTEM_ENVIRONMENT_ID', ...entry.variables].map((name) => `${name}=${env[name] ?? ''}`),
                    ...listed,
                    ...replies,
                ]),
        });
        const [entries, failures] = yield* Effect.partition(trees, (file) => Effect.mapBoth(pass.recall(file, evaluated(workspaceRoot, file)), { onFailure: (error): [string, Error] => [file, error], onSuccess: (entry) => ({ file, entry }) }), { concurrency: 'unbounded' });
        const results = yield* Effect.forEach(entries, ({ file, entry }) => Effect.map(treeProjects(entry, settings, context, anchor), (projects) => [file, { projects }] as const));
        yield* link(workspaceRoot, Function.constant(entries.flatMap(({ entry }) => edges(entry))));
        return yield* Array.match(failures, { onEmpty: () => Effect.succeed(results), onNonEmpty: (errors) => Effect.fail(new AggregateCreateNodesError(errors, results)) });
    }),
];

const { name } = plugin;

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes, name };
