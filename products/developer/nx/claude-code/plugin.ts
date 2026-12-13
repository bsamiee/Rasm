import { join } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, FileSystem, Schema } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({
        outputPath: Plugin.outputPath,
        marketplace: Marketplace.Location,
    }),
    technology: 'claude-code',
    versionActions: true,
    nodes: (_missed, { options: { outputPath, marketplace }, workspaceRoot, isProject, targetName, readProjectName, unregistered, pack, install }) =>
        Effect.fnUntraced(function* (file) {
            const fs = yield* FileSystem.FileSystem;
            const root = Manifest.root(file);
            const [{ name, version }, packaged, listed] = yield* Effect.all(
                [NxWorkspace.decodeFile(Manifest.Json, file, { root: workspaceRoot }), fs.exists(join(workspaceRoot, root, 'package.json')), fs.exists(join(workspaceRoot, marketplace))],
                { concurrency: 'unbounded' },
            );
            const projectName = readProjectName(root, name);
            const archive = `${name}.zip`;
            const built = [targetName('build')];
            return {
                projects: {
                    ...((version !== undefined || packaged) && {
                        [root]: {
                            ...(!isProject(root) && { name: projectName }),
                            ...(version !== undefined && { release: { version: { versionActionsOptions: { marketplace } } } }),
                            targets: [
                                ...(version === undefined ? [] : [pack(root, { name: archive, outputPath, projectName, dependsOn: built, metadata: { description: `Packs ${name} into ${archive}`, help: Plugin.help('claude plugin validate --help') } })]),
                                install({
                                    dependsOn: built,
                                    ...(listed && { options: { marketplace } }),
                                    metadata: { description: `Installs the build of ${name} into Claude Code`, help: Plugin.help('claude plugin install --help', '--scope', 'project') },
                                }),
                            ],
                        },
                    }),
                },
                ...unregistered(root, [file, marketplace].map(escapeGlob)),
            };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
