import { dirname, relative } from 'node:path';
import { parentPort, workerData } from 'node:worker_threads';
import { recorded } from '@rasm/nx/worker';
import { Array, Cause, Effect, Result, Schema } from 'effect';
import { getDirectoryFromWorkingDir, getStorybookInfo, normalizeStories } from 'storybook/internal/common';
import { mapStaticDir } from 'storybook/internal/core-server';

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Tuple([Schema.String, Schema.String]).annotate({ description: 'The absolute path of a Storybook main config and the workspace root its stories folders resolve against' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.gen(function* () {
    const [main, workingDir] = yield* Schema.decodeUnknownEffect(Task)(workerData);
    const loaded = yield* recorded;
    const configDir = dirname(main);
    const { frameworkPackage, addons, mainConfig } = yield* Effect.tryPromise({ try: () => getStorybookInfo(configDir, workingDir), catch: (cause) => new Cause.UnknownError(cause, `getStorybookInfo refuses ${main}`) });
    const staticPaths = (mainConfig.staticDirs ?? []).map((entry) =>
        Result.try({
            try: () => relative(workingDir, mapStaticDir(entry, configDir).staticPath),
            catch: () => getDirectoryFromWorkingDir({ configDir, workingDir, directory: typeof entry === 'string' ? entry : entry.from }),
        }),
    );
    return {
        named: [...Array.fromNullishOr(frameworkPackage), ...addons],
        stories: Array.isArray(mainConfig.stories) && mainConfig.stories.length > 0 ? normalizeStories(mainConfig.stories, { configDir, workingDir }) : [],
        staticPaths: staticPaths.map(Result.merge),
        staticFound: staticPaths.every(Result.isSuccess),
        loaded,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await read.pipe(Effect.scoped, Effect.runPromise));
