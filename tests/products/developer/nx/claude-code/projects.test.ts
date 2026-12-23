import plugin from '@rasm/nx-claude-code';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const PACKAGE = { 'plugins/delegate/package.json': '{ "name": "@acme/delegate", "private": true }' };

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { plugin: 'a plugin its manifest versions', project: 'delegate', files: { 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }' }, tags: ['release'], targets: ['attach', 'check', 'check--claude-code', 'clean', 'install', 'pack'] },
    {
        plugin: 'a versioned plugin Vite bundles, whose sources are no valid plugin yet',
        project: 'delegate',
        files: { 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }', 'plugins/delegate/vite.config.ts': 'export default {};\n' },
        tags: ['release'],
        targets: ['attach', 'clean', 'install', 'pack'],
    },
    { plugin: 'a workspace package with an unversioned plugin', project: '@acme/delegate', files: { ...PACKAGE, 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate" }' }, tags: [], targets: ['check', 'check--claude-code', 'install'] },
])('gives $plugin the targets $targets', async ({ project, files, tags, targets }, { workspace }) => {
    const graph = await workspace.write(files).graph(plugin);

    expect(Record.map(graph.nodes, ({ data }) => ({ tags: data.tags, targets: Record.keys(data.targets ?? {}).toSorted() }))).toStrictEqual({ [project]: { tags, targets } });
});

it('makes an unversioned plugin folder a project once a package.json joins it', async ({ workspace }) => {
    const before = await workspace.write({ 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate" }' }).graph(plugin);
    const after = await workspace.write(PACKAGE).graph(plugin);

    expect([before, after].map(({ nodes }) => Record.keys(nodes))).toStrictEqual([[], ['@acme/delegate']]);
});

it.for([
    { manifest: 'cut short', text: '{ "name": "delegate"' },
    { manifest: 'with an empty name', text: '{ "name": "" }' },
])('refuses a plugin manifest $manifest, naming its file', async ({ text }, { workspace }) => {
    const graph = workspace.write({ 'plugins/delegate/.claude-plugin/plugin.json': text }).graph(plugin);

    await expect(graph).rejects.toSatisfy(matchError(/^plugins\/delegate\/\.claude-plugin\/plugin\.json: undecodable/v));
});
