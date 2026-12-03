import { dirname, posix } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import web from '@nx/web/package.json' with { type: 'json' };
import { infer, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, Predicate } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { supportedExtensions } from 'storybook/internal/common';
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/.storybook/main{${supportedExtensions.join(',')}}`, function* (files, workspace) {
    return yield* workspace.forEach(
        files.filter((file) => workspace.isProject(dirname(dirname(file)))),
        Effect.fnUntraced(function* (file) {
            const root = dirname(dirname(file));
            const config = yield* workspace.memoize(file, read(workspace, file));
            const inputs = [
                workspace.input(root),
                '{workspaceRoot}/{projectRoot}/.storybook/**/*',
                ...config.globs.map((at) => posix.join('{workspaceRoot}', at)),
                ...(yield* workspace.configInputs(root, config)),
                { input: 'default', projects: config.projects },
                { input: 'default', projects: config.projects, dependencies: true as const },
            ];
            const written = workspace.options.outputPath ?? posix.join(root, 'storybook-static');
            const needs = { options: { cwd: root }, dependsOn: ['codegen--*', '^codegen--*'], inputs };
            const targets = {
                'build--storybook': {
                    executor: 'nx:run-commands',
                    ...needs,
                    options: { ...needs.options, command: [storybook.name, 'build', ...(workspace.options.outputPath === undefined ? [] : ['--output-dir', posix.relative(root, workspace.options.outputPath)])] },
                    cache: true,
                    outputs: [posix.join('{workspaceRoot}', written), ...['output-dir', 'o'].map((option) => `{projectRoot}/{options.${option}}`)],
                    metadata: { description: `Builds the static Storybook of the project stories with ${storybook.name} build`, help: { command: `${workspace.exec} ${storybook.name} build --help`, example: { args: ['--test'] } } },
                },
                'preview--storybook': {
                    executor: `${web.name}:file-server`,
                    dependsOn: ['build--storybook'],
                    continuous: true,
                    readyWhen: { signal: true as const },
                    inputs,
                    options: { staticFilePath: written, watch: false, cors: false },
                    metadata: { description: `Serves the static Storybook build--storybook writes with ${web.name}:file-server`, help: { command: `${workspace.exec} nx run --help`, example: { options: { port: 4400 } } } },
                },
                'serve--storybook': {
                    command: `${storybook.name} dev`,
                    ...needs,
                    continuous: true,
                    readyWhen: { logMatches: 'Storybook ready!' },
                    metadata: { description: `Serves the project stories with ${storybook.name} dev`, help: { command: `${workspace.exec} ${storybook.name} dev --help`, example: { args: ['--port=<port>'] } } },
                },
            };
            return { projects: { [root]: { metadata: { technologies: [storybook.name] }, targets } } };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createNodes };
