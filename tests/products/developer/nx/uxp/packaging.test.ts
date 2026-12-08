import { globSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import uxp from '@rasm/nx-uxp';
import { packageArchive } from '@rasm/nx/executors/package';
import { it } from '@rasm/testing/nx';
import type { Workspace } from '@rasm/testing/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTINGS = { outputPath: '.artifacts/uxp/{projectName}' };

const PANEL = {
    '.gitignore': '.artifacts\n*.log\n',
    'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }',
    'panel/index.html': '<!doctype html><title>Panel</title>\n',
    'panel/scripts/main.js': 'export const main = 1;\n',
    'panel/debug.log': 'ignored\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) => {
    const opened = ZipFile.openSync(join(workspace.root, archive));
    const entries = [...opened.keys()].toSorted();
    opened.closeSync();
    return entries;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp packaging', () => {
    it('writes exactly the .ccx file that pack outputs match', async ({ workspace }) => {
        const graph = await workspace.write(PANEL).graph(uxp, SETTINGS);
        const before = workspace.files('tmp');

        await workspace.execute(packageArchive, { graph, project: 'com.example.panel', target: 'pack' });
        const written = workspace.files('tmp').difference(before);

        expect([...written]).toStrictEqual([...workspace.cached({ graph, project: 'com.example.panel', target: 'pack' })]);
        expect(written.size).toBe(1);
    });

    it('packs only files owned by the extension when another UXP extension is nested inside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...PANEL,
                'panel/nested/manifest.json': PANEL['panel/manifest.json'].replace('com.example.panel', 'com.example.nested'),
                'panel/nested/index.html': '<!doctype html><title>Nested panel</title>\n',
            })
            .graph(uxp, SETTINGS);

        await workspace.execute(packageArchive, { graph, project: 'com.example.panel', target: 'pack' });
        const archives = globSync('.artifacts/uxp/com.example.panel/*.ccx', { cwd: workspace.root });

        expect(archives).toHaveLength(1);
        expect(archives.flatMap((archive) => listed(workspace, archive))).toStrictEqual(['index.html', 'manifest.json', 'scripts/main.js']);
    });

    it('replaces every earlier .ccx archive in the output folder and keeps other files', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...PANEL,
                '.artifacts/uxp/com.example.panel/com.example.panel-1.2.2.ccx': 'stale',
                '.artifacts/uxp/com.example.panel/notes.txt': 'kept',
            })
            .graph(uxp, SETTINGS);

        await workspace.execute(packageArchive, { graph, project: 'com.example.panel', target: 'pack' });
        const left = readdirSync(join(workspace.root, '.artifacts/uxp/com.example.panel')).toSorted();

        expect(left).toStrictEqual(['com.example.panel.ccx', 'notes.txt']);
        expect(listed(workspace, '.artifacts/uxp/com.example.panel/com.example.panel.ccx')).toStrictEqual(['index.html', 'manifest.json', 'scripts/main.js']);
    });

    it('packs upstream build outputs instead of source and omits source maps', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...PANEL,
                'panel/project.json': '{ "name": "com.example.panel", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/panel"] } } }',
                '.artifacts/vite/panel/manifest.json': PANEL['panel/manifest.json'],
                '.artifacts/vite/panel/main.js': 'module.exports = 1;\n',
                '.artifacts/vite/panel/main.js.map': '{}\n',
            })
            .graph(uxp, SETTINGS);

        await workspace.execute(packageArchive, { graph, project: 'com.example.panel', target: 'pack' });

        expect(listed(workspace, '.artifacts/uxp/com.example.panel/com.example.panel.ccx')).toStrictEqual(['main.js', 'manifest.json']);
    });

    it.for([
        { case: 'a workspaceRoot-prefixed outputPath', options: { outputPath: '{workspaceRoot}/.artifacts/uxp/{projectName}' }, expected: '.artifacts/uxp/com.example.panel/com.example.panel.ccx' },
        { case: 'the default projectRoot outputPath', options: {}, expected: 'panel/com.example.panel.ccx' },
    ])('resolves {workspaceRoot}-prefixed pack outputs cleanly for $case', async ({ options, expected }, { workspace }) => {
        const graph = await workspace.write(PANEL).graph(uxp, options);

        await workspace.execute(packageArchive, { graph, project: 'com.example.panel', target: 'pack' });

        expect(graph.nodes['com.example.panel']?.data.targets?.['pack']?.outputs).toStrictEqual([`{workspaceRoot}/${expected}`]);
        expect([...workspace.cached({ graph, project: 'com.example.panel', target: 'pack' })]).toStrictEqual([expected]);
    });
});
