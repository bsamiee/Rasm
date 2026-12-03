import { dirname, posix } from 'node:path';
import web from '@nx/web/package.json' with { type: 'json' };
import { caching, infer } from '@rasm/nx/inference';
import { line } from '@rasm/nx/runtime';
import { Array, Effect, Schema } from 'effect';
import { supportedExtensions } from 'storybook/internal/common';
import storybook from 'storybook/package.json' with { type: 'json' };
import { read } from '#/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes } = infer(import.meta.url, `**/.storybook/main{${supportedExtensions.join(',')}}`, Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), function* (files, { outputPath }, workspace) {
    const pass = yield* caching<Effect.Success<ReturnType<typeof read>>>({ modules: [import.meta.resolve('#/config'), import.meta.resolve('#/worker')] });
    return yield* workspace.forEach(
        files.filter((file) => workspace.holds(dirname(dirname(file)))),
        Effect.fnUntraced(function* (file) {
            const root = dirname(dirname(file));
            const { packages, linked, globs, loaded } = yield* pass.recall(file, read(workspace.workspaceRoot, file));
            const inputs = [
                ...(workspace.input(root) === 'production' ? ['production', '{workspaceRoot}/{projectRoot}/.storybook/**/*', '^production'] : ['default', '^default']),
                ...[...globs, ...loaded.filter((at) => posix.dirname(at) !== root)].map((at) => posix.join('{workspaceRoot}', at)),
                ...(yield* workspace.compilerOptions(root)),
                ...(Array.isReadonlyArrayNonEmpty(linked)
                    ? [
                          { input: 'default', projects: linked },
                          { input: 'default', projects: linked, dependencies: true as const },
                      ]
                    : []),
                { externalDependencies: packages },
            ];
            const written = outputPath ?? posix.join(root, 'storybook-static');
            const needs = { options: { cwd: root }, dependsOn: ['codegen--*', '^codegen--*'], inputs };
            const targets = {
                'build--storybook': {
                    command: line([storybook.name, 'build', ...(outputPath === undefined ? [] : ['--output-dir', posix.relative(root, outputPath)])]),
                    ...needs,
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
