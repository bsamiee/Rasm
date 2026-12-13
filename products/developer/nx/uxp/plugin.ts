import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, FileSystem, Option, Schema } from 'effect';
import { locateManifests } from '#/locate-manifests';

// --- [MODELS] --------------------------------------------------------------------------

const Marker = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ manifestVersion: Schema.Unknown, host: Schema.Unknown })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${UxpManifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath }),
    technology: 'uxp',
    versionActions: true,
    nodes:
        (_missed, { workspaceRoot, options, readProjectName, targetName, executor, pack, install, unregistered }) =>
        (file) =>
            FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file))).pipe(
                Effect.flatMap((text) =>
                    Option.isNone(Marker(text))
                        ? Effect.succeed<ReturnType<typeof unregistered>>({ sources: [escapeGlob(file)] })
                        : Effect.gen(function* () {
                              const [{ id }, { UxpPackage }] = yield* Effect.all([locateManifests.decode(file)(text), Effect.promise(() => import('@rasm/uxp/package.node'))]);
                              const root = posix.dirname(file);
                              const built = [targetName('build'), `^${targetName('build')}`];
                              const name = readProjectName(root, id);
                              return {
                                  projects: {
                                      [root]: {
                                          name,
                                          metadata: { host: 'adobe' },
                                          release: { version: {} },
                                          targets: [
                                              pack(root, { name: `${id}${UxpPackage.archive}`, outputPath: options.outputPath, projectName: name, dependsOn: built, metadata: { description: 'Writes the Adobe UXP .ccx archive from build outputs or project sources' } }),
                                              install({ dependsOn: built, metadata: { description: 'Installs the unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry' } }),
                                              {
                                                  verb: 'serve',
                                                  target: {
                                                      executor: executor('serve'),
                                                      continuous: true,
                                                      dependsOn: built,
                                                      inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                                      metadata: { description: 'Serves the unpacked Adobe UXP plugin build to running hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' },
                                                  },
                                              },
                                          ],
                                      },
                                  },
                                  ...unregistered(root, [escapeGlob(file)]),
                              };
                          }),
                ),
            ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
