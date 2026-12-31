import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { ClaudeCodeManifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${ClaudeCodeManifest.file}`,
    options: Schema.Struct({ outputPath: Plugin.outputPath, marketplace: ClaudeCodeManifest.MarketplaceFile }),
    technology: 'claude-code',
    versionActions: true,
    nodes:
        (_missed, { options: { outputPath, marketplace }, workspaceRoot, isProject, namedInput, executor, nxExecutor, targetName, readProjectName, resolveOutput, pack, install }) =>
        (file) =>
            Effect.map(NxWorkspace.decodeFile(ClaudeCodeManifest.Json, file, { root: workspaceRoot }), ({ name, version }) => {
                const root = ClaudeCodeManifest.root(file);
                const registered = isProject(root);
                const projectName = readProjectName(root, name);
                const vite = Plugin.hasConfig(join(workspaceRoot, root), 'vite');
                const mark = posix.join(root, 'icons/mark.svg');
                const render = !vite && existsSync(join(workspaceRoot, mark));
                const folder = posix.join(resolveOutput(outputPath, root, projectName), 'dist');
                const help = Plugin.help('claude plugin validate --help');
                const hasMarketplace = existsSync(join(workspaceRoot, marketplace));
                const sync = hasMarketplace ? { syncGenerators: [executor('marketplaces')] } : {};
                const built = { dependsOn: [targetName('build')], ...sync };
                const copy = ['bash', '-o', 'pipefail', '-c', 'git -C "$1" ls-files -z --cached --others --exclude-standard | rsync -a --mkpath --from0 --files-from=- --ignore-missing-args "$1/" "$2"', '_', root, folder];
                const run = (...commands: string[][]) => ({ executor: nxExecutor('run'), cache: true, options: { commands } });
                const build = { ...run(['rm', '-rf', folder], copy, ['resvg', mark, posix.join(folder, posix.dirname(ClaudeCodeManifest.file), 'icon.png')]), inputs: ['default', { runtime: 'resvg --version' }], outputs: [NxWorkspace.fileset(folder)] };
                const inputs = [namedInput(root), ...(vite || render ? [{ dependentTasksOutputFiles: '**/*' }] : []), ...(vite ? [] : [{ runtime: 'claude --version' }])];
                const metadata = { description: `Validates ${name} through ${vite ? 'its Vite build' : 'claude plugin validate --strict'}`, help };
                return {
                    ...((version !== undefined || registered || existsSync(join(workspaceRoot, root, 'package.json'))) && {
                        projects: {
                            [root]: {
                                ...(!registered && { name: projectName }),
                                namedInputs: { default: ['{projectRoot}/**/*'] },
                                ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                                targets: [
                                    ...(render ? [{ verb: 'build', target: build }] : []),
                                    ...(version === undefined ? [] : [pack(root, { name: `${name}.zip`, outputPath, projectName, ...built, metadata: { description: `Packs ${name} into ${name}.zip`, help } })]),
                                    { verb: 'check', merge: true, target: { ...(vite || render ? built : sync), ...(vite ? { executor: 'nx:noop' } : run(['claude', 'plugin', 'validate', '--strict', render ? folder : root])), inputs, metadata } },
                                    install({ ...built, ...(hasMarketplace && { options: { marketplace } }), metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') } }),
                                ],
                            },
                        },
                        listings: [escapeGlob(marketplace), escapeGlob(mark), Plugin.configFile('vite', escapeGlob(root))],
                    }),
                    folders: [root],
                };
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
