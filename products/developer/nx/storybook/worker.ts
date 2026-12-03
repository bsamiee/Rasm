import { dirname, relative } from 'node:path';
import { parentPort, workerData } from 'node:worker_threads';
import { recorded } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Schema } from 'effect';
import { getStorybookInfo, normalizeStories } from 'storybook/internal/common';
import { mapStaticDir } from 'storybook/internal/core-server';

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Tuple([Schema.String, Schema.String]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.gen(function* () {
    const [main, workingDir] = yield* Schema.decodeUnknownEffect(Task)(workerData);
    const loaded = yield* recorded;
    const configDir = dirname(main);
    const { frameworkPackage, addons, mainConfig } = yield* Effect.tryPromise({ try: () => getStorybookInfo(configDir, workingDir), catch: (cause) => new Cause.UnknownError(cause, `getStorybookInfo refuses ${main}`) });
    const mapped = (mainConfig.staticDirs ?? []).map(Option.liftThrowable((entry: NonNullable<typeof mainConfig.staticDirs>[number]) => relative(workingDir, mapStaticDir(entry, configDir).staticPath)));
    return {
        named: [...Array.fromNullishOr(frameworkPackage), ...addons],
        stories: Array.isArray(mainConfig.stories) && mainConfig.stories.length > 0 ? normalizeStories(mainConfig.stories, { configDir, workingDir }) : [],
        staticPaths: Array.getSomes(mapped),
        staticFound: mapped.every(Option.isSome),
        loaded,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await read.pipe(Effect.scoped, Effect.runPromise));
