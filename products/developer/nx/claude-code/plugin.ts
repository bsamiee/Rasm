import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { ClaudeCodeManifest } from '#/manifest';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${ClaudeCodeManifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, marketplace: ClaudeCodeManifest.MarketplaceFile }),
    technology: 'claude-code',
    versionActions: true,
    nodes:
        (_missed, { options: { outputPath, marketplace }, workspaceRoot, isProject, namedInput, executor, nxExecutor, targetName, readProjectName, pack, install }) =>
        (file) =>
            Effect.map(NxWorkspace.decodeFile(ClaudeCodeManifest.Json, file, { root: workspaceRoot }), ({ name, version }) => {
                const root = ClaudeCodeManifest.root(file);
                const registered = isProject(root);
                const buildTargets = [targetName('build')];
                const hasMarketplace = existsSync(join(workspaceRoot, marketplace));
                const sync = hasMarketplace ? { syncGenerators: [executor('marketplaces')] } : {};
                return {
                    ...((version !== undefined || registered || existsSync(join(workspaceRoot, root, 'package.json'))) && {
                        projects: {
                            [root]: {
                                ...(!registered && { name: readProjectName(root, name) }),
                                namedInputs: { default: ['{projectRoot}/**/*'] },
                                ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                                targets: [
                                    ...(version === undefined ? [] : [pack(root, { name: `${name}.zip`, outputPath, projectName: readProjectName(root, name), dependsOn: buildTargets, ...sync, metadata: { description: `Packs ${name} into ${name}.zip`, help: Plugin.help('claude plugin validate --help') } })]),
                                    ...(Plugin.hasConfig(join(workspaceRoot, root), 'vite')
                                        ? [
                                              {
                                                  verb: 'check',
                                                  merge: true,
                                                  target: { executor: 'nx:noop', dependsOn: buildTargets, ...sync, inputs: [namedInput(root), { dependentTasksOutputFiles: '**/*' }], metadata: { description: `Validates ${name} through its Vite build`, help: Plugin.help('claude plugin validate --help') } },
                                              },
                                          ]
                                        : [
                                              {
                                                  verb: 'check',
                                                  merge: true,
                                                  target: {
                                                      executor: nxExecutor('run'),
                                                      cache: true,
                                                      ...sync,
                                                      inputs: [namedInput(root), { runtime: 'claude --version' }],
                                                      options: { commands: [['claude', 'plugin', 'validate', '--strict', root]] },
                                                      metadata: { description: `Validates ${name} through claude plugin validate --strict`, help: Plugin.help('claude plugin validate --help') },
                                                  },
                                              },
                                          ]),
                                    install({ dependsOn: buildTargets, ...sync, ...(hasMarketplace && { options: { marketplace } }), metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') } }),
                                ],
                            },
                        },
                        listings: [escapeGlob(marketplace), Plugin.configFile('vite', escapeGlob(root))],
                    }),
                    folders: [root],
                };
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
