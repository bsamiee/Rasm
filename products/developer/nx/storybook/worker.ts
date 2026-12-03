import { dirname, relative } from 'node:path';
import { parentPort, workerData } from 'node:worker_threads';
import { recorded } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Schema } from 'effect';
import { Channel } from 'storybook/internal/channels';
import { getStorybookInfo, loadAllPresets, normalizeStories } from 'storybook/internal/common';
import { mapStaticDir } from 'storybook/internal/core-server';
import type { Loaded } from '#/config';

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Tuple([Schema.String, Schema.String]);
type Task = typeof Task.Encoded;

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.gen(function* () {
    const [main, workingDir] = yield* Schema.decodeUnknownEffect(Task)(workerData);
    const loaded = yield* recorded;
    const configDir = dirname(main);
    const { frameworkPackage, addons } = yield* Effect.tryPromise({ try: () => getStorybookInfo(configDir, workingDir), catch: (cause) => new Cause.UnknownError(cause, `getStorybookInfo refuses ${main}`) });
    const presets = yield* Effect.tryPromise({ try: () => loadAllPresets({ configDir, configType: 'PRODUCTION', corePresets: [], overridePresets: [], channel: new Channel({}) }), catch: (cause) => new Cause.UnknownError(cause, `loadAllPresets refuses ${main}`) });
    const [stories, staticDirs = []] = yield* Effect.tryPromise({ try: () => Promise.all([presets.apply('stories', []), presets.apply('staticDirs')]), catch: (cause) => new Cause.UnknownError(cause, `the presets of ${main} refuse stories or staticDirs`) });
    const mapped = staticDirs.map(Option.liftThrowable((entry: (typeof staticDirs)[number]) => relative(workingDir, mapStaticDir(entry, configDir).staticPath)));
    return {
        named: [...Array.fromNullishOr(frameworkPackage), ...addons],
        stories: Array.match(stories, { onEmpty: Array.empty, onNonEmpty: (entries) => normalizeStories(entries, { configDir, workingDir }) }),
        staticPaths: Array.getSomes(mapped),
        staticFound: mapped.every(Option.isSome),
        loaded,
    } satisfies Loaded;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await read.pipe(Effect.scoped, Effect.runPromise));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Task };
