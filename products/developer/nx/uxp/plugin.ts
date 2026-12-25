import { join, posix } from 'node:path';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, FileSystem, Option, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const HOSTS = ['darwin', 'win32'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeMarker = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ manifestVersion: Schema.Unknown, host: Schema.Unknown, addon: Schema.optionalKey(Schema.Unknown) })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${UxpManifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath }),
    technology: 'uxp',
    versionActions: true,
    nodes: (_missed, { workspaceRoot, options, readProjectName, targetName, executor, pack, install }) =>
        Effect.fnUntraced(function* (file: string) {
            const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
            return yield* Option.match(decodeMarker(text), {
                onNone: () => Effect.succeed({}),
                onSome: Effect.fnUntraced(function* ({ addon }) {
                    const { id } = yield* NxWorkspace.decode(UxpManifest.Package, file)(text);
                    const root = posix.dirname(file);
                    const name = readProjectName(root, id);
                    const build = targetName('build');
                    const dependsOn = [build, ...(addon === undefined ? [] : [`^${build}`])];
                    return {
                        projects: {
                            [root]: {
                                name,
                                metadata: { host: 'adobe', platforms: [...HOSTS] },
                                release: { version: {} },
                                targets: [
                                    pack(root, { name: `${id}.ccx`, outputPath: options.outputPath, projectName: name, dependsOn, metadata: { description: 'Writes the Adobe UXP .ccx archive from build outputs or project sources' } }),
                                    { ...install({ dependsOn, metadata: { description: 'Installs the unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry' } }), platforms: HOSTS },
                                    {
                                        verb: 'serve',
                                        platforms: HOSTS,
                                        target: {
                                            executor: executor('serve'),
                                            continuous: true,
                                            dependsOn,
                                            inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                            metadata: { description: 'Serves the unpacked Adobe UXP plugin build to running hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' },
                                        },
                                    },
                                ],
                            },
                        },
                    };
                }),
            });
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
