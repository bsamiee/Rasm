import { join, posix } from 'node:path';
import { env, platform } from 'node:process';
import { AggregateCreateNodesError, type CreateNodes } from '@nx/devkit';
import { emitPluginWorkerLog, hashObject } from '@nx/devkit/internal';
import { anchored, caching, inferring, linking } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, type Cause, Effect, FileSystem, Function, type PlatformError, Schema, Struct } from 'effect';
import { findReply } from '#/file-api';
import plugin from '#/package.json' with { type: 'json' };
import { inferProjects } from '#/targets';
import { type Entry, evaluate, MANIFEST } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    '**/CMakePresets.json',
    inferring(Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), run, function* (matched, { outputPath }, context) {
        const { workspaceRoot } = context;
        const fs = yield* FileSystem.FileSystem;
        const anchor = anchored(workspaceRoot);
        const trees = yield* Effect.filter(matched, (file) => fs.exists(join(workspaceRoot, posix.dirname(file), MANIFEST)), { concurrency: 'unbounded' });
        const pass = yield* caching<Entry, PlatformError.PlatformError | Cause.UnknownError>({
            name: 'cmake.hash',
            modules: [import.meta.resolve('#/workspace'), import.meta.resolve('#/file-api')],
            extra: Effect.fnUntraced(
                function* ({ tree, configures, variables }) {
                    const replies = yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(findReply(workspaceRoot, tree, preset)));
                    return [hashObject({ platform, replies, values: variables.map((variable) => env[variable]) })];
                },
                Effect.provideService(FileSystem.FileSystem, fs),
            ),
        });
        const [entries, failures] = yield* Effect.partition(trees, (file) => Effect.mapBoth(pass.recall(file, evaluate(workspaceRoot, file)), { onFailure: (error): [string, Error] => [file, error], onSuccess: (entry) => ({ file, entry }) }), { concurrency: 'unbounded' });
        yield* Effect.forEach(
            entries.flatMap(({ entry }) => entry.warnings),
            (warning) => Effect.sync(() => emitPluginWorkerLog('warn', warning)),
            { discard: true },
        );
        const results = entries.map(({ file, entry }) => [file, { projects: inferProjects(entry, outputPath, context, anchor) }] as const);
        const edges = entries.flatMap(({ entry }) => entry.readings).flatMap(Struct.get('edges'));
        yield* link(workspaceRoot, Function.constant(Array.dedupeWith(edges, (left, right) => left.source === right.source && left.target === right.target)));
        return yield* Array.match(failures, { onEmpty: () => Effect.succeed(results), onNonEmpty: (errors) => Effect.fail(new AggregateCreateNodesError(errors, results)) });
    }),
];

const { name } = plugin;

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes, name };
