import uxp from '@rasm/nx-uxp';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const FILES = { 'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }', 'panel/project.json': '{ "name": "panel-plugin", "targets": { "compile": { "executor": "nx:noop" } } }' };

// --- [TESTS] ---------------------------------------------------------------------------

it('packs, installs, and serves the plugin after the target building it', async ({ workspace }) => {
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
