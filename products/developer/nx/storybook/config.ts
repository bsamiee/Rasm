import { posix } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Effect, Predicate } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import storybook from 'storybook/package.json' with { type: 'json' };
import type { evaluate } from '#/worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandGroups = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : expandGroups(flat);
};

const read = Effect.fnUntraced(function* ({ load, findPackages }: Workspace, file: string) {
    const { named, stories, statics, loaded } = yield* load<typeof evaluate>(file, {});
    const framework = findPackages(file, [storybook.name, ...named]);
    const config = findPackages(file, [], loaded);
    return {
        packages: Array.dedupe([...framework.packages, ...config.packages]),
        projects: framework.projects,
        globs: Array.dedupe([...stories.map(({ directory, files }) => posix.join(directory, expandGroups(files))).filter(isContainedRelativePath), ...statics.filter(Predicate.isNotNull).map(normalizePath).filter(isContainedRelativePath).map(escapeGlob)]),
        loaded,
        ...(statics.every(Predicate.isNotNull) ? { sources: loaded, installed: [...framework.installed, ...config.installed] } : { sources: [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
