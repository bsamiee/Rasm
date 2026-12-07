import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Effect, FileSystem, Option, Predicate, Schema, Struct } from 'effect';
import { UxpError } from '#/errors';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct(Struct.Record(['outputPath', 'packTargetName', 'installTargetName', 'serveTargetName', 'attachTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString))),
    technology: 'uxp',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (file, context) {
        const text = yield* Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(join(context.workspaceRoot, file)));
        const parsed = yield* Schema.decodeEffect(Json)(text).pipe(Effect.mapError(UxpError.of({ _tag: 'Undecodable' }, file)));
        const manifest = yield* Option.liftPredicate(parsed, Predicate.and(Predicate.hasProperty('manifestVersion'), Predicate.hasProperty('host'))).pipe(Option.as(Manifest.decode(file)(text)), Effect.transposeOption);
        const root = posix.dirname(file);
        const input = context.input(root);
        return Option.match(manifest, {
            onNone: () => ({ sources: [escapeGlob(file)] }),
            onSome: ({ id }) => {
                const name = context.readProjectName(root, id);
                const outputPath = context.resolveOutput(context.options.outputPath ?? '{projectRoot}', root, name);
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
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
