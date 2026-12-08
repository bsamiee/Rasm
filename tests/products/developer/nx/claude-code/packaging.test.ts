import { globSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import plugin from '@rasm/nx-claude-code';
import { packageArchive } from '@rasm/nx/executors/package';
import { it } from '@rasm/testing/nx';
import type { Workspace } from '@rasm/testing/workspace';
import { describe, expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) => {
    const opened = ZipFile.openSync(join(workspace.root, archive));
    const entries = [...opened.keys()].toSorted();
    opened.closeSync();
    return entries;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code packaging', () => {
    it('packs dependency build outputs into <pluginName>.zip, omitting source maps and replacing earlier archives', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n',
                'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
                'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
                'plugins/claude/delegate/project.json': '{ "name": "@rasm/delegate", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/delegate"] } } }',
                '.artifacts/vite/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
                '.artifacts/vite/delegate/hooks/hooks.json': '{ "modules": ["./register.js"] }',
                '.artifacts/vite/delegate/hooks/register.js': 'export function register() {}\n',
                '.artifacts/vite/delegate/hooks/register.js.map': '{}',
                '.artifacts/claude-code/@rasm/delegate/stale.zip': 'old',
            })
            .graph(plugin, { outputPath: '.artifacts/claude-code/{projectName}' });

        await workspace.execute(packageArchive, { graph, project: '@rasm/delegate', target: 'pack' });

        const files = readdirSync(join(workspace.root, '.artifacts/claude-code/@rasm/delegate'));

        expect(files).toStrictEqual(['delegate.zip']);
        expect(listed(workspace, '.artifacts/claude-code/@rasm/delegate/delegate.zip')).toStrictEqual(['.claude-plugin/plugin.json', 'hooks/hooks.json', 'hooks/register.js']);
        expect([...workspace.cached({ graph, project: '@rasm/delegate', target: 'pack' })]).toStrictEqual(['.artifacts/claude-code/@rasm/delegate/delegate.zip']);
    });

    it('packs source files directly when no build target writes outputs', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n',
                'plugins/claude/solo/.claude-plugin/plugin.json': '{ "name": "solo", "version": "1.0.0" }',
                'plugins/claude/solo/skills/guide/SKILL.md': '# Guide\n',
            })
            .graph(plugin, { outputPath: '.artifacts/claude-code/{projectName}' });

        await workspace.execute(packageArchive, { graph, project: 'solo', target: 'pack' });

        const archives = globSync('.artifacts/claude-code/solo/*.zip', { cwd: workspace.root });

        expect(archives).toStrictEqual(['.artifacts/claude-code/solo/solo.zip']);
        expect(listed(workspace, archives[0] ?? '')).toStrictEqual(['.claude-plugin/plugin.json', 'skills/guide/SKILL.md']);
    });

    it('packs into {projectRoot} by default and resolves {workspaceRoot}-prefixed outputs cleanly', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'plugins/claude/solo/.claude-plugin/plugin.json': '{ "name": "solo", "version": "1.0.0" }',
                'plugins/claude/solo/skills/guide/SKILL.md': '# Guide\n',
            })
            .graph(plugin);

        await workspace.execute(packageArchive, { graph, project: 'solo', target: 'pack' });

        expect({
            outputs: graph.nodes['solo']?.data.targets?.['pack']?.outputs,
            cached: [...workspace.cached({ graph, project: 'solo', target: 'pack' })],
            entries: listed(workspace, 'plugins/claude/solo/solo.zip'),
        }).toStrictEqual({
            outputs: ['{workspaceRoot}/plugins/claude/solo/solo.zip'],
            cached: ['plugins/claude/solo/solo.zip'],
            entries: ['.claude-plugin/plugin.json', 'skills/guide/SKILL.md'],
        });
    });
});
