import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Effect, FileSystem, Predicate, Schema } from 'effect';
import { UxpError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${UxpManifest.file}`,
    options: Schema.Struct({ outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))) }),
    technology: 'uxp',
    versionActions: true,
    nodes: (_missed, context) =>
        Effect.fnUntraced(
            function* (file) {
                const { id } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(context.workspaceRoot, file))).pipe(
                    Effect.flatMap(Schema.decodeEffect(Json)),
                    Effect.filterOrFail(Predicate.and(Predicate.hasProperty('manifestVersion'), Predicate.hasProperty('host'))),
                    Effect.flatMap(Schema.decodeUnknownEffect(UxpManifest.Package.to)),
                    Effect.catchTag('SchemaError', UxpError.of({ _tag: 'Undecodable' }, file)),
                );
                const root = posix.dirname(file);
                const name = context.readProjectName(root, id);
                const outputPath = context.resolveOutput(context.options.outputPath, root, name);
                const build = context.targetName('build');
                const built = [build, `^${build}`];
                return {
                    projects: {
                        [root]: {
                            name,
                            metadata: { host: 'adobe' },
                            release: { version: {} },
                            targets: [
                                context.pack(root, { name: `${id}${UxpPackage.archive}`, outputPath, dependsOn: built, metadata: { description: 'Writes the Adobe UXP .ccx archive from build outputs or project sources' } }),
                                context.install({ dependsOn: built, metadata: { description: 'Installs the unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry' } }),
                                {
                                    verb: 'serve',
                                    target: {
                                        executor: context.executor('serve'),
                                        continuous: true,
                                        dependsOn: built,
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
