import { dirname, relative } from 'node:path';
import { Array, Effect, Function, Option } from 'effect';
import { Channel } from 'storybook/internal/channels';
import { getStorybookInfo, loadAllPresets, normalizeStories } from 'storybook/internal/common';
import { mapStaticDir } from 'storybook/internal/core-server';

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot: workingDir }: { readonly entry: string; readonly workspaceRoot: string }) {
    const configDir = dirname(entry);
    const { frameworkPackage, addons } = yield* Effect.promise(() => getStorybookInfo(configDir, workingDir));
    const presets = yield* Effect.promise(() => loadAllPresets({ configDir, configType: 'PRODUCTION', corePresets: [], overridePresets: [], channel: new Channel({}) }));
    const [stories, staticDirs = []] = yield* Effect.promise(() => Promise.all([presets.apply('stories', []), presets.apply('staticDirs')]));
    return {
        named: [...Array.fromNullishOr(frameworkPackage), ...addons],
        stories: Array.match(stories, { onEmpty: Array.empty, onNonEmpty: (entries) => normalizeStories(entries, { configDir, workingDir }) }),
        statics: staticDirs.map((directory) => Option.liftThrowable(mapStaticDir)(directory, configDir).pipe(Option.match({ onNone: Function.constNull, onSome: ({ staticPath }) => relative(workingDir, staticPath) }))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
