import { posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STORYBOOK_GLOB = '**/.storybook/main.{js,ts,jsx,tsx,mjs,mts,mtsx,cjs,cts,ctsx}';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    buildStorybookTargetName: Schema.optionalKey(Schema.NonEmptyString),
    previewStorybookTargetName: Schema.optionalKey(Schema.NonEmptyString),
    storybookTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

const Reply = Schema.Struct({
    named: Schema.Array(Schema.String),
    stories: Schema.Array(Schema.Struct({ directory: Schema.String, files: Schema.String })),
    statics: Schema.Array(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandGroups = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : expandGroups(flat);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const WORKER_SPECIFIER = import.meta.resolve('#/worker');
const WORKER_PATH = fileURLToPath(WORKER_SPECIFIER);

const plugin = createPlugin({
    module: import.meta.url,
    worker: WORKER_SPECIFIER,
    glob: STORYBOOK_GLOB,
    technology: 'storybook',
    options: Options,
    nodes: Effect.fnUntraced(function* (file, options, context) {
        const { workspaceRoot, exec, executor, targetName, isProject, isContained, input, resolveOutput, unregistered } = context;
        const root = posix.dirname(posix.dirname(file));
        if (!isProject(root)) {
            return unregistered(root);
        }
        const resolved = yield* evaluate(WORKER_PATH, workspaceRoot, file, Reply, {}, { fresh: true });
        const framework = evaluate.findPackages(workspaceRoot, file, ['storybook', ...resolved.named]);
        const configPkgs = evaluate.findPackages(workspaceRoot, file, [], resolved.loaded);
        const packages = Array.dedupe([...framework.packages, ...configPkgs.packages]);
        const globs = Array.dedupe([
            ...resolved.stories
                .map(({ directory, files }) => ({ directory: normalizePath(directory), files }))
                .filter(({ directory }) => isContained(directory))
                .map(({ directory, files }) => posix.join(escapeGlob(directory), expandGroups(files))),
            ...resolved.statics.map(normalizePath).filter(isContained).map(escapeGlob),
        ]);
        const baseInput = input(root);
        const configInput = yield* evaluate.configInputs({
            workspaceRoot,
            root,
            input: baseInput,
            loaded: resolved.loaded,
            packages,
        });
        const projectInputs: NonNullable<TargetConfiguration['inputs']> =
            framework.projects.length > 0
                ? [
                      { input: 'default', projects: [...framework.projects] },
                      { input: 'default', projects: [...framework.projects], dependencies: true as const },
                  ]
                : [];
        const storyInputs: NonNullable<TargetConfiguration['inputs']> = baseInput === 'production' ? ['{workspaceRoot}/{projectRoot}/.storybook/**/*', '{workspaceRoot}/{projectRoot}/**/*.stories.*', '^{projectRoot}/**/*.stories.*'] : [];
        const inputs: NonNullable<TargetConfiguration['inputs']> = Array.dedupe([baseInput, ...storyInputs, ...globs.map((at) => posix.join('{workspaceRoot}', at)), ...configInput.inputs, ...projectInputs]);
        const resolvedOutput = options.outputPath === undefined ? undefined : resolveOutput(options.outputPath, root);
        const written = resolvedOutput ?? posix.join(root, 'storybook-static');
        const targets = [
            {
                verb: 'build-storybook',
                target: {
                    executor: 'nx:run-commands',
                    options: {
                        cwd: root,
                        command: ['storybook', 'build', ...(resolvedOutput === undefined ? [] : ['--output-dir', posix.relative(root, resolvedOutput) || '.'])],
                    },
                    dependsOn: [...configInput.dependsOn],
                    cache: true,
                    inputs,
                    outputs: [posix.join('{workspaceRoot}', escapeGlob(written)), '{projectRoot}/{options.output-dir}', '{projectRoot}/{options.o}'],
                    metadata: {
                        description: 'Builds the static Storybook bundle for this project',
                        help: { command: `${exec} storybook build --help`, example: { args: ['--test'] } },
                    },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'preview-storybook',
                target: {
                    executor: executor('preview'),
                    dependsOn: [targetName('build-storybook')],
                    continuous: true,
                    readyWhen: { signal: true as const },
                    inputs,
                    options: { staticFilePath: written },
                    metadata: {
                        description: 'Serves the built static Storybook bundle over HTTP and emits an Nx ready signal once listening',
                        help: { command: `${exec} nx run --help`, example: { options: { port: 4400 } } },
                    },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'storybook',
                target: {
                    executor: 'nx:run-commands',
                    options: { cwd: root, command: ['storybook', 'dev'] },
                    dependsOn: [...configInput.dependsOn],
                    inputs,
                    continuous: true,
                    readyWhen: { logMatches: 'Storybook ready!' },
                    metadata: {
                        description: 'Starts the Storybook development server for this project',
                        help: { command: `${exec} storybook dev --help`, example: { args: ['--port=<port>'] } },
                    },
                } satisfies TargetConfiguration,
            },
        ];
        return {
            projects: { [root]: { targets } },
            sources: Array.dedupe([...resolved.loaded, posix.join(root, 'package.json'), posix.join(root, 'project.json')]).map(escapeGlob),
            installed: Array.dedupe([...framework.installed, ...configPkgs.installed]),
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
