import { dirname, relative } from 'node:path';
import { answer } from '@rasm/nx/worker';
import { Array, Effect, Option, Schema } from 'effect';
import { Channel } from 'storybook/internal/channels';
import { getStorybookInfo, loadAllPresets, normalizeStories } from 'storybook/internal/common';
import { mapStaticDir } from 'storybook/internal/core-server';

// --- [COMPOSITION] ---------------------------------------------------------------------

await answer(Schema.Tuple([Schema.String, Schema.String]), function* ([main, workingDir]) {
    const configDir = dirname(main);
    const { frameworkPackage, addons } = yield* Effect.promise(() => getStorybookInfo(configDir, workingDir));
    const presets = yield* Effect.promise(() => loadAllPresets({ configDir, configType: 'PRODUCTION', corePresets: [], overridePresets: [], channel: new Channel({}) }));
    const [stories, staticDirs = []] = yield* Effect.promise(() => Promise.all([presets.apply('stories', []), presets.apply('staticDirs')]));
    return {
        named: [...Array.fromNullishOr(frameworkPackage), ...addons],
        stories: Array.match(stories, { onEmpty: Array.empty, onNonEmpty: (entries) => normalizeStories(entries, { configDir, workingDir }) }),
        statics: staticDirs.map((entry) => Option.getOrNull(Option.map(Option.liftThrowable(mapStaticDir)(entry, configDir), ({ staticPath }) => relative(workingDir, staticPath)))),
    };
});
