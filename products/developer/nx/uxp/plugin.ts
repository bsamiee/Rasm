import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Cause, Effect, FileSystem, Predicate, Schema, Struct } from 'effect';
import { Uxp } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const RawJson = Schema.fromJsonString(Schema.Unknown);

const Options = Schema.Struct(Struct.Record(['outputPath', 'packTargetName', 'installTargetName', 'serveTargetName', 'attachTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Uxp.MANIFEST_FILE}`,
    options: Options,
    technology: 'uxp',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (file, options, context) {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(join(context.workspaceRoot, file));
        const parsed = yield* Schema.decodeEffect(RawJson)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
        const isUxp = Predicate.hasProperty(parsed, 'manifestVersion') && Predicate.hasProperty(parsed, 'host');
        return yield* isUxp
            ? Effect.gen(function* () {
                  const { id } = yield* Schema.decodeUnknownEffect(Uxp.Manifest)(parsed).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
                  const root = posix.dirname(file);
                  const sourceInput = context.input(root);
                  const outputPath = context.resolveOutput(options.outputPath ?? '{projectRoot}', root, context.isProject(root) ? undefined : id);
                  const archiveName = `${id}${Uxp.ARCHIVE_EXT}`;
                  return {
                      projects: {
                          [root]: {
                              ...(!context.isProject(root) && { name: id }),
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
                                          inputs: [sourceInput, `^${sourceInput}`, { dependentTasksOutputFiles: '**/*' }],
                                          outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archiveName))],
                                          options: { outputPath, name: archiveName },
                                          metadata: { description: 'Writes the Adobe UXP .ccx archive from build outputs or project sources' },
                                      } satisfies TargetConfiguration,
                                  },
                                  {
                                      verb: 'install',
                                      target: {
                                          executor: context.executor('install'),
                                          dependsOn: ['build', '^build'],
                                          inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                          parallelism: false,
                                          metadata: { description: 'Installs the unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry' },
                                      } satisfies TargetConfiguration,
                                  },
                                  {
                                      verb: 'serve',
                                      target: {
                                          executor: context.executor('serve'),
                                          continuous: true,
                                          dependsOn: ['build', '^build'],
                                          inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                          metadata: { description: 'Serves the unpacked Adobe UXP plugin build to running hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' },
                                      } satisfies TargetConfiguration,
                                  },
                              ],
                          },
                      },
                      ...context.unregistered(root, [escapeGlob(file)]),
                  };
              })
            : Effect.succeed({ sources: [escapeGlob(file)] });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
