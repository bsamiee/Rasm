import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, marketplace: Manifest.MarketplaceFile }),
    technology: 'claude-code',
    versionActions: true,
    nodes:
        (_missed, { options: { outputPath, marketplace }, workspaceRoot, isProject, input, nxExecutor, targetName, readProjectName, unregistered, pack, install }) =>
        (file) =>
            Effect.map(NxWorkspace.decodeFile(Manifest.Json, file, { root: workspaceRoot }), ({ name, version }) => {
                const root = Manifest.root(file);
                const registered = isProject(root);
                const built = [targetName('build')];
                return {
                    ...((version !== undefined || registered || existsSync(join(workspaceRoot, root, 'package.json'))) && {
                        projects: {
                            [root]: {
                                ...(!registered && { name: readProjectName(root, name) }),
                                namedInputs: { default: ['{projectRoot}/**/*'] },
                                ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                                targets: [
                                    ...(version === undefined ? [] : [pack(root, { name: `${name}.zip`, outputPath, projectName: readProjectName(root, name), dependsOn: built, metadata: { description: `Packs ${name} into ${name}.zip`, help: Plugin.help('claude plugin validate --help') } })]),
                                    ...(Plugin.hasConfig(join(workspaceRoot, root), 'vite')
                                        ? []
                                        : [
                                              {
                                                  verb: 'check',
                                                  merge: true,
                                                  target: {
                                                      executor: nxExecutor('run'),
                                                      cache: true,
                                                      inputs: [input(root), { runtime: 'claude --version' }],
                                                      options: { commands: [['claude', 'plugin', 'validate', '--strict', root]] },
                                                      metadata: { description: `Validates ${name} through claude plugin validate --strict`, help: Plugin.help('claude plugin validate --help') },
                                                  },
                                              },
                                          ]),
                                    install({ dependsOn: built, ...(existsSync(join(workspaceRoot, marketplace)) && { options: { marketplace } }), metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') } }),
                                ],
                            },
                        },
                        listings: [escapeGlob(marketplace), posix.join(escapeGlob(root), 'vite.config.{ts,mts,cts,js,mjs,cjs}')],
                    }),
                    ...(registered ? { sources: [escapeGlob(file)] } : unregistered(root, [escapeGlob(file)])),
                };
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
