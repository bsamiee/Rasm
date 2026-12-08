import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Effect, FileSystem, Predicate, Schema, Struct } from 'effect';
import { UxpError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({ outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))), ...Struct.Record(['packTargetName', 'installTargetName', 'serveTargetName', 'attachTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString)) }),
    technology: 'uxp',
    versionActions: true,
    nodes: (_missed, context) =>
        Effect.fnUntraced(
            function* (file) {
                const { id } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(context.workspaceRoot, file))).pipe(
                    Effect.flatMap(Schema.decodeEffect(Json)),
                    Effect.filterOrFail(Predicate.and(Predicate.hasProperty('manifestVersion'), Predicate.hasProperty('host'))),
                    Effect.flatMap(Schema.decodeUnknownEffect(Manifest)),
                    Effect.catchTag('SchemaError', UxpError.of({ _tag: 'Undecodable' }, file)),
                );
                const root = posix.dirname(file);
                const input = context.input(root);
                const name = context.readProjectName(root, id);
                const outputPath = context.resolveOutput(context.options.outputPath, root, name);
                const archive = `${id}.ccx`;
                return {
                    projects: {
                        [root]: {
                            name,
                            metadata: { host: 'adobe' },
                            release: { version: {} },
                            targets: [
                                {
                                    verb: 'pack',
                                    release: true,
                                    target: {
                                        executor: context.nxExecutor('package'),
                                        cache: true,
                                        dependsOn: ['build', '^build'],
                                        inputs: [input, `^${input}`, { dependentTasksOutputFiles: '**/*' }],
                                        outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archive))],
                                        options: { outputPath, name: archive },
                                        metadata: { description: 'Writes the Adobe UXP .ccx archive from build outputs or project sources' },
                                    },
                                },
                                {
                                    verb: 'install',
                                    target: {
                                        executor: context.executor('install'),
                                        dependsOn: ['build', '^build'],
                                        inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                        parallelism: false,
                                        metadata: { description: 'Installs the unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry' },
                                    },
                                },
                                {
                                    verb: 'serve',
                                    target: {
                                        executor: context.executor('serve'),
                                        continuous: true,
                                        dependsOn: ['build', '^build'],
                                        inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                        metadata: { description: 'Serves the unpacked Adobe UXP plugin build to running hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' },
                                    },
                                },
                            ],
                        },
                    },
                    ...context.unregistered(root, [escapeGlob(file)]),
                };
            },
            (nodes, file) => Effect.catchTag(nodes, 'NoSuchElementError', () => Effect.succeed({ sources: [escapeGlob(file)] })),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
