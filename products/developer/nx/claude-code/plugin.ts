import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, FileSystem, Schema } from 'effect';
import { Manifest, Marketplace } from '#/manifest';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, marketplace: Marketplace.Location }),
    technology: 'claude-code',
    versionActions: true,
    nodes: (_missed, { options: { outputPath, marketplace }, workspaceRoot, isProject, input, nxExecutor, targetName, readProjectName, unregistered, pack, install }) =>
        Effect.fnUntraced(function* (file) {
            const fs = yield* FileSystem.FileSystem;
            const root = Manifest.root(file);
            const [{ name, version }, packaged, listed] = yield* Effect.all([NxWorkspace.decodeFile(Manifest.Json, file, { root: workspaceRoot }), fs.exists(join(workspaceRoot, root, 'package.json')), fs.exists(join(workspaceRoot, marketplace))], { concurrency: 'unbounded' });
            const projectName = readProjectName(root, name);
            const archive = `${name}.zip`;
            const built = [targetName('build')];
            const bundled = Plugin.hasConfig(join(workspaceRoot, root), 'vite');
            const registered = isProject(root);
            return {
                projects: {
                    ...((version !== undefined || packaged) && {
                        [root]: {
                            ...(!registered && { name: projectName }),
                            ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                            targets: [
                                ...(version === undefined ? [] : [pack(root, { name: archive, outputPath, projectName, dependsOn: built, metadata: { description: `Packs ${name} into ${archive}`, help: Plugin.help('claude plugin validate --help') } })]),
                                ...(bundled
                                    ? []
                                    : [
                                          {
                                              verb: 'check',
                                              merge: true,
                                              target: {
                                                  executor: nxExecutor('run'),
                                                  cache: true,
                                                  inputs: [input(root), { runtime: 'claude --version' }],
                                                  options: { commands: [{ command: ['claude', 'plugin', 'validate', '--strict', root], cwd: '.' }] },
                                                  metadata: { description: `Validates ${name} through claude plugin validate --strict`, help: Plugin.help('claude plugin validate --help') },
                                              },
                                          },
                                      ]),
                                install({ dependsOn: built, ...(listed && { options: { marketplace } }), metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') } }),
                            ],
                        },
                    }),
                },
                ...(registered ? { sources: [escapeGlob(file)] } : unregistered(root, [escapeGlob(file)])),
                listings: [escapeGlob(marketplace), posix.join(escapeGlob(root), 'vite.config.{ts,mts,cts,js,mjs,cjs}')],
            };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
