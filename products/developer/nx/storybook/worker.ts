import { createRequire } from 'node:module';
import { dirname, relative, resolve, win32 } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Option, Predicate, Schema } from 'effect';
import type { Channel } from 'storybook/internal/channels';
import type { getStorybookInfo, loadAllPresets, normalizeStories } from 'storybook/internal/common';

// --- [MODELS] --------------------------------------------------------------------------

const StaticDirObject = Schema.Struct({
    from: Schema.NonEmptyString,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseStaticFrom = (entry: unknown, configDir: string, workingDir: string): Option.Option<string> => {
    if (Predicate.isString(entry)) {
        const lastColon = entry.lastIndexOf(':');
        const isWindowsDriveOnly = win32.isAbsolute(entry) && lastColon === 1;
        const from = lastColon !== -1 && !isWindowsDriveOnly ? entry.slice(0, lastColon) : entry;
        return from.length === 0 ? Option.none() : Option.some(relative(workingDir, resolve(configDir, from)));
    }
    return Option.map(Schema.decodeUnknownOption(StaticDirObject)(entry), ({ from }) => relative(workingDir, resolve(configDir, from)));
};

const importResolved = <A>(resolver: NodeJS.Require, specifier: string, entry: string) =>
    Effect.try({
        try: () => pathToFileURL(resolver.resolve(specifier)).href,
        catch: (cause) => new Cause.UnknownError(cause, `${entry} resolves no ${specifier}`),
    }).pipe(
        Effect.flatMap((url) =>
            Effect.tryPromise({
                try: (): Promise<A> => import(url),
                catch: (cause) => new Cause.UnknownError(cause, `${entry} failed to import ${specifier}`),
            }),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot: workingDir }: { readonly entry: string; readonly workspaceRoot: string }) {
    const resolver = createRequire(entry);
    const [{ Channel: StorybookChannel }, { getStorybookInfo: readInfo, loadAllPresets: loadPresets, normalizeStories: normalize }] = yield* Effect.all(
        [
            importResolved<{ readonly Channel: typeof Channel }>(resolver, 'storybook/internal/channels', entry),
            importResolved<{ readonly getStorybookInfo: typeof getStorybookInfo; readonly loadAllPresets: typeof loadAllPresets; readonly normalizeStories: typeof normalizeStories }>(resolver, 'storybook/internal/common', entry),
        ],
        { concurrency: 'unbounded' },
    );
    const configDir = dirname(entry);
    const { frameworkPackage, addons } = yield* Effect.tryPromise({
        try: () => readInfo(configDir, workingDir),
        catch: (cause) => new Cause.UnknownError(cause, `${entry}: getStorybookInfo failed`),
    });
    const presets = yield* Effect.tryPromise({
        try: () => loadPresets({ configDir, configType: 'PRODUCTION', corePresets: [], overridePresets: [], channel: new StorybookChannel({}) }),
        catch: (cause) => new Cause.UnknownError(cause, `${entry}: loadAllPresets failed`),
    });
    const [stories, rawStaticDirs] = yield* Effect.tryPromise({
        try: () => Promise.all([presets.apply('stories', []), presets.apply('staticDirs')]),
        catch: (cause) => new Cause.UnknownError(cause, `${entry}: failed to read stories or staticDirs presets`),
    });
    return {
        named: Array.dedupe([...Array.fromNullishOr(frameworkPackage), ...addons]),
        stories: Array.match(stories, {
            onEmpty: Array.empty<{ readonly directory: string; readonly files: string }>,
            onNonEmpty: (entries) => normalize(entries, { configDir, workingDir }).map(({ directory, files }) => ({ directory, files })),
        }),
        statics: Array.dedupe(Array.getSomes((rawStaticDirs ?? []).map((directory) => parseStaticFrom(directory, configDir, workingDir)))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
