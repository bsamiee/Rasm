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
                const projectName = readProjectName(root, name);
                const vite = Plugin.hasConfig(join(workspaceRoot, root), 'vite');
                const help = Plugin.help('claude plugin validate --help');
                const hasMarketplace = existsSync(join(workspaceRoot, marketplace));
                const sync = hasMarketplace ? { syncGenerators: [executor('marketplaces')] } : {};
                const built = { dependsOn: [targetName('build')], ...sync };
                return {
                    ...((version !== undefined || registered || existsSync(join(workspaceRoot, root, 'package.json'))) && {
                        projects: {
                            [root]: {
                                ...(!registered && { name: projectName }),
                                namedInputs: { default: ['{projectRoot}/**/*'] },
                                ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                                targets: [
                                    ...(version === undefined ? [] : [pack(root, { name: `${name}.zip`, outputPath, projectName, ...built, metadata: { description: `Packs ${name} into ${name}.zip`, help } })]),
                                    {
                                        verb: 'check',
                                        merge: true,
                                        target: {
                                            ...sync,
                                            ...(vite ? { executor: 'nx:noop', dependsOn: built.dependsOn } : { executor: nxExecutor('run'), cache: true, options: { commands: [['claude', 'plugin', 'validate', '--strict', root]] } }),
                                            inputs: [namedInput(root), vite ? { dependentTasksOutputFiles: '**/*' } : { runtime: 'claude --version' }],
                                            metadata: { description: `Validates ${name} through ${vite ? 'its Vite build' : 'claude plugin validate --strict'}`, help },
                                        },
                                    },
                                    install({ ...built, ...(hasMarketplace && { options: { marketplace } }), metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') } }),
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
