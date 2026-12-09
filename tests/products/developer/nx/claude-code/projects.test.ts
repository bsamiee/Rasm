import plugin from '@rasm/nx-claude-code';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code inference', () => {
    it('emits versioned plugins and manifests beside package.json, skipping unversioned skill folders, with zero host or technology tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.claude-plugin/marketplace.json': '{ "name": "rasm", "plugins": [] }',
                'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
                'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
                'plugins/claude/standalone/.claude-plugin/plugin.json': '{ "name": "standalone", "version": "1.2.3" }',
                'plugins/claude/draft/package.json': '{ "name": "@rasm/draft", "private": true }',
                'plugins/claude/draft/.claude-plugin/plugin.json': '{ "name": "draft" }',
                'plugins/shared/code/.claude-plugin/plugin.json': '{ "name": "code" }',
            })
            .graph(plugin, { outputPath: '.artifacts/claude-code/{projectName}' });

        expect({
            names: Record.keys(graph.nodes).toSorted(),
            delegateTargets: Record.keys(graph.nodes['@rasm/delegate']?.data.targets ?? {}).toSorted(),
            standaloneTags: graph.nodes['standalone']?.data.tags,
            draftTags: graph.nodes['@rasm/draft']?.data.tags,
            draftTargets: Record.keys(graph.nodes['@rasm/draft']?.data.targets ?? {}).toSorted(),
            unportable: Workspace.unportable(graph),
        }).toStrictEqual({
            names: ['@rasm/delegate', '@rasm/draft', 'standalone'],
            delegateTargets: ['attach', 'clean', 'install', 'pack'],
            standaloneTags: ['release'],
            draftTags: [],
            draftTargets: ['install'],
            unportable: [],
        });
        expect(graph.nodes['@rasm/delegate']?.data).toMatchObject({
            root: 'plugins/claude/delegate',
            tags: ['release'],
            metadata: { technologies: ['claude-code'] },
            release: { version: { versionActions: '@rasm/nx-claude-code/version-actions' } },
        });
        expect(graph.nodes['@rasm/delegate']?.data.targets?.['install']).toMatchObject({
            executor: '@rasm/nx:run',
            options: { commands: [['claude', 'plugin', 'install', 'delegate', '--marketplace', '.']], cwd: '.' },
        });
    });

    it('omits --marketplace from install when no marketplace file exists and busts cache when package.json is added beside an unversioned manifest', async ({ workspace }) => {
        workspace.write({ 'plugins/shared/tool/.claude-plugin/plugin.json': '{ "name": "tool" }' });
        const before = await workspace.graph(plugin);

        expect(before.nodes).toStrictEqual({});

        const after = await workspace.write({ 'plugins/shared/tool/package.json': '{ "name": "@rasm/tool", "private": true }' }).graph(plugin);

        expect(after.nodes['@rasm/tool']?.data.targets?.['install']).toMatchObject({
            options: { commands: [['claude', 'plugin', 'install', 'tool']], cwd: '.' },
        });
    });

    it('supports optional target name overrides', async ({ workspace }) => {
        const graph = await workspace.write({ 'plugins/claude/alpha/.claude-plugin/plugin.json': '{ "name": "alpha", "version": "1.0.0" }' }).graph(plugin, { packTargetName: 'bundle', installTargetName: 'setup', cleanTargetName: 'purge', attachTargetName: 'upload' });

        expect(Record.keys(graph.nodes['alpha']?.data.targets ?? {}).toSorted()).toStrictEqual(['bundle', 'purge', 'setup', 'upload']);
        expect(graph.nodes['alpha']?.data.targets?.['upload']?.dependsOn).toStrictEqual(['bundle']);
    });

    it('refuses a malformed plugin manifest, naming the file', async ({ workspace }) => {
        const pending = workspace.write({ 'plugins/claude/broken/.claude-plugin/plugin.json': '{ invalid' }).graph(plugin);

        await expect(pending).rejects.toSatisfy(refused(/^plugins\/claude\/broken\/\.claude-plugin\/plugin\.json does not decode/u));
    });

    it('tolerates null nx fields in package.json and prioritizes project.json name when resolving outputPath', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'plugins/claude/alpha/package.json': '{ "name": "@rasm/alpha", "nx": null, "private": true }',
                'plugins/claude/alpha/.claude-plugin/plugin.json': '{ "name": "alpha", "version": "1.0.0" }',
                'plugins/claude/beta/project.json': '{ "name": "custom-beta" }',
                'plugins/claude/beta/package.json': '{ "name": "@rasm/beta", "private": true }',
                'plugins/claude/beta/.claude-plugin/plugin.json': '{ "name": "beta", "version": "1.0.0" }',
            })
            .graph(plugin, { outputPath: '{workspaceRoot}/.artifacts/claude-code/{projectName}' });

        expect(graph.nodes['@rasm/alpha']?.data.targets?.['pack']?.outputs).toStrictEqual(['{workspaceRoot}/.artifacts/claude-code/@rasm/alpha/alpha.zip']);
        expect(graph.nodes['custom-beta']?.data.targets?.['pack']).toMatchObject({
            outputs: ['{workspaceRoot}/.artifacts/claude-code/custom-beta/beta.zip'],
            options: { outputPath: '.artifacts/claude-code/custom-beta', name: 'beta.zip' },
        });
    });
});
