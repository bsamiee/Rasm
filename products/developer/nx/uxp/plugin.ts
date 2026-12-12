import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Cause, Effect, FileSystem, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Marker = Schema.Struct({ manifestVersion: Schema.Unknown, host: Schema.Unknown });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${UxpManifest.file}`,
    options: Schema.Struct({ outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))) }),
    technology: 'uxp',
    versionActions: true,
    nodes: (_missed, context) => (file) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const [text, { UxpPackage }] = yield* Effect.all([fs.readFileString(join(context.workspaceRoot, file)), Effect.promise(() => import('@rasm/uxp/package.node'))]);
            const undecodable = NxError.from({ _tag: 'Undecodable', files: [file] }, file);
            const parsed = yield* Schema.decodeEffect(Json)(text).pipe(Effect.mapError(undecodable));
            if (!Schema.is(Marker)(parsed)) {
                return yield* new Cause.NoSuchElementError(`${file} lacks manifestVersion or host`).pipe(Effect.fail);
            }
            const { id } = yield* Schema.decodeUnknownEffect(UxpManifest.Package.to)(parsed).pipe(Effect.mapError(undecodable));
            const root = posix.dirname(file);
            const name = context.readProjectName(root, id);
            const outputPath = context.resolveOutput(context.options.outputPath, root, name);
            const build = context.targetGlob('build');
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
        }).pipe(Effect.catchTag('NoSuchElementError', () => Effect.succeed({ sources: [escapeGlob(file)] }))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
