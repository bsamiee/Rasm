import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { Cause, Effect, FileSystem, Option, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) }));
const Options = Schema.Struct({
    outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
    marketplace: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('.claude-plugin/marketplace.json'))),
    ...Struct.Record(['packTargetName', 'installTargetName', 'cleanTargetName', 'attachTargetName'], Schema.optionalKey(Schema.NonEmptyString)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/.claude-plugin/plugin.json',
    options: Options,
    technology: 'claude-code',
    versionActions: true,
    nodes: (_missed, { options, workspaceRoot, input, isProject, nxExecutor, readJson, readProjectName, resolveOutput }) =>
        Effect.fnUntraced(function* (file) {
            const fs = yield* FileSystem.FileSystem;
            const root = posix.dirname(posix.dirname(file));
            const [packageFile, marketplace] = [posix.join(root, 'package.json'), paths.normalizeRoot(options.marketplace)];
            const [{ name, version }, listed] = yield* Effect.all([
                fs.readFileString(join(workspaceRoot, file)).pipe(
                    Effect.flatMap(Schema.decodeEffect(PluginManifest)),
                    Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
                ),
                fs.exists(join(workspaceRoot, marketplace)),
            ]);
            const [projectName, archive, sourceInput] = [readProjectName(root, name), `${name}.zip`, input(root)];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            return {
                projects: {
                    ...((version !== undefined || Option.isSome(readJson(packageFile, Schema.Unknown))) && {
                        [root]: {
                            ...(!isProject(root) && { name: projectName }),
                            ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                            targets: [
                                ...(version === undefined
                                    ? []
                                    : [
                                          {
                                              verb: 'pack',
                                              release: true,
                                              target: {
                                                  executor: nxExecutor('package'),
                                                  dependsOn: ['build{,--*}'],
                                                  cache: true,
                                                  inputs: [sourceInput, `^${sourceInput}`, { dependentTasksOutputFiles: '**/*' }],
                                                  outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archive))],
                                                  options: { outputPath, name: archive },
                                                  metadata: { description: `Packs ${name} into ${archive}`, help: { command: 'claude plugin validate --help', example: {} } },
                                              },
                                          },
                                      ]),
                                {
                                    verb: 'install',
                                    target: {
                                        executor: nxExecutor('run'),
                                        dependsOn: ['build{,--*}'],
                                        options: { commands: [['claude', 'plugin', 'install', name, ...(listed ? ['--marketplace', posix.dirname(marketplace).replace(/(?:^|\/)\.claude-plugin$/u, '') || '.'] : [])]], cwd: '.' },
                                        metadata: { description: `Installs ${name} through claude plugin install`, help: { command: 'claude plugin install --help', example: { args: ['--scope', 'project'] } } },
                                    },
                                },
                            ],
                        },
                    }),
                },
                sources: [file, packageFile, posix.join(root, 'project.json'), marketplace].map(escapeGlob),
            };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
