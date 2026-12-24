import process from 'node:process';
import uxp from '@rasm/nx-uxp';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const PANEL = { manifestVersion: 5, id: 'com.example.panel', name: 'Panel', version: '1.2.3', host: { app: 'PS', minVersion: '24.0.0' } };

const FILES = { 'panel/manifest.json': Formatter.formatJson(PANEL), 'panel/project.json': '{ "name": "panel-plugin", "targets": { "compile": { "executor": "nx:noop" } } }' };

// --- [TESTS] ---------------------------------------------------------------------------

it('makes no project of a Chrome Manifest V3 extension', async ({ workspace }) => {
    const graph = await workspace.write({ 'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph(uxp);

    expect(graph.nodes).toStrictEqual({});
});

it.for([
    { hosts: 'one host', manifest: PANEL },
    { hosts: 'several hosts', manifest: { ...PANEL, manifestVersion: 6, name: 'Suite', version: '2.0.0', main: 'index.html', host: Record.collect({ PS: '25.0.0', ID: '20.0.0' }, (app, minVersion) => ({ app, minVersion })) } },
])('makes a released project named by its plugin id, for the systems Adobe UXP runs on, of a manifest stating $hosts', async ({ manifest }, { workspace }) => {
    const graph = await workspace.write({ 'panel/manifest.json': Formatter.formatJson(manifest) }).graph(uxp);

    expect(Record.map(graph.nodes, ({ data: { root, tags, metadata } }) => ({ root, tags, metadata }))).toMatchObject({ [manifest.id]: { root: 'panel', tags: ['release'], metadata: { platforms: ['darwin', 'win32'] } } });
});

it('names the project by the workspace package beside its manifest', async ({ workspace }) => {
    const graph = await workspace.write({ 'package.json': '{ "name": "repo", "private": true, "workspaces": ["plugins/*"] }', 'plugins/panel/package.json': '{ "name": "@scope/panel", "private": true }', 'plugins/panel/manifest.json': Formatter.formatJson(PANEL) }).graph(uxp);

    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ '@scope/panel': 'plugins/panel' });
});

it('refuses a UXP manifest missing its id and version, naming the file', async ({ workspace }) => {
    await expect(workspace.write({ 'panel/manifest.json': '{ "manifestVersion": 5, "host": {} }' }).graph(uxp)).rejects.toSatisfy(matchError(/^panel\/manifest\.json: undecodable/v));
});

it('packs, installs, and serves the plugin after the target building it, on a system with Adobe hosts', async ({ workspace }) => {
    vi.spyOn(process, 'platform', 'get').mockReturnValue('darwin');
    const ordinary = await workspace.write(FILES).graph(uxp);
    const custom = await workspace.graph(uxp, { buildTargetName: 'compile' }, ordinary);

    expect([ordinary, custom].map((graph) => ['pack', 'install', 'serve'].map((target) => workspace.context({ graph, project: 'panel-plugin', target }).taskGraph?.dependencies[`panel-plugin:${target}`]?.map(({ id }) => id)))).toStrictEqual([
        [[], [], []],
        [['panel-plugin:compile'], ['panel-plugin:compile'], ['panel-plugin:compile']],
    ]);
});

it.for([
    { folder: 'the project folder', options: {}, archive: 'panel/com.example.panel.ccx' },
    { folder: 'the output path named for the project', options: { outputPath: '.artifacts/uxp/{projectName}' }, archive: '.artifacts/uxp/panel-plugin/com.example.panel.ccx' },
])('packs the plugin into a .ccx named by its id under $folder', async ({ options, archive }, { workspace }) => {
    const graph = await workspace.write(FILES).graph(uxp, options);

    expect(Workspace.outputs({ graph, project: 'panel-plugin', target: 'pack' })).toStrictEqual([archive]);
});
