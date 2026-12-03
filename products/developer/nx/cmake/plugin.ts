import { join, posix } from 'node:path';
import { env, platform } from 'node:process';
import { emitPluginWorkerLog, hashObject } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { Array, type Cause, Effect, FileSystem, type PlatformError, Schema, Struct } from 'effect';
import { findReply } from '#/file-api';
import { inferProjects } from '#/targets';
import { type Entry, evaluate, MANIFEST } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, '**/CMakePresets.json', Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), function* (files, { outputPath }, workspace) {
    const fs = yield* FileSystem.FileSystem;
    const pass = yield* workspace.caching<Entry, PlatformError.PlatformError | Cause.UnknownError>({
        modules: [import.meta.resolve('#/workspace'), import.meta.resolve('#/file-api')],
        extra: Effect.fnUntraced(
            function* ({ tree, configures, variables }) {
                const replies = yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(findReply(workspace.workspaceRoot, tree, preset)));
                return [hashObject({ platform, replies, values: variables.map((variable) => env[variable]) })];
            },
            Effect.provideService(FileSystem.FileSystem, fs),
        ),
    });
    const trees = yield* Effect.filter(files, (file) => fs.exists(join(workspace.workspaceRoot, posix.dirname(file), MANIFEST)), { concurrency: 'unbounded' });
    const entries = yield* workspace.forEach(trees, (file) => pass.recall(file, evaluate(workspace.workspaceRoot, file)));
    yield* Effect.forEach(
        entries.flatMap(([, { warnings }]) => warnings),
        (warning) => Effect.sync(() => emitPluginWorkerLog('warn', warning)),
        { discard: true },
    );
    const edges = entries.flatMap(([, { readings }]) => readings).flatMap(Struct.get('edges'));
    yield* workspace.link(() => Array.dedupeWith(edges, (left, right) => left.source === right.source && left.target === right.target));
    return entries.map(([file, entry]) => [file, { projects: inferProjects(entry, outputPath, workspace) }]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
