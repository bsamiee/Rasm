import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { inside, isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Effect, Option, Schema } from 'effect';
import storybook from 'storybook/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

const Config = Schema.Struct({
    loaded: Schema.Array(Schema.String),
    named: Schema.Array(Schema.String),
    stories: Schema.Array(Schema.Struct({ directory: Schema.String, files: Schema.String })),
    statics: Schema.String.pipe(Schema.OptionFromNullOr, Schema.Array),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandGroups = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : expandGroups(flat);
};

const require = createRequire(import.meta.url);

const read = Effect.fnUntraced(function* ({ load, findPackages }: Workspace, file: string) {
    const { named, stories, statics, loaded } = yield* load(require.resolve('#/worker'), file, Config);
    const framework = findPackages(file, [storybook.name, ...named]);
    const config = findPackages(file, [], loaded);
    return {
        packages: Array.dedupe([...framework.packages, ...config.packages]),
        projects: framework.projects,
        globs: Array.dedupe([...stories.map(({ directory, files }) => posix.join(directory, expandGroups(files))).filter(inside('.')), ...Array.getSomes(statics).map(normalizePath).filter(isWorkspacePath).map(escapeGlob)]),
        loaded,
        ...(statics.every(Option.isSome) ? { sources: loaded, installed: [...framework.installed, ...config.installed] } : { sources: [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
