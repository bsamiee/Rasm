import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import uxp from '@rasm/nx-uxp';
import UxpVersionActions from '@rasm/nx-uxp/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const FILE = 'panel/manifest.json';
const GRAPH: ProjectGraph = { nodes: { 'com.example.panel': { name: 'com.example.panel', type: 'app', data: { root: 'panel' } } }, dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifestText = (version: string) => `{\n\t"manifestVersion": 5,\n\t"id": "com.example.panel",\n\t"name": "Panel",\n\t"version": "${version}",\n\t"host": { "app": "PS", "minVersion": "24.0.0" }\n}\n`;

const versioned = async (workspace: Workspace, text: string) => {
    const graph = await workspace.write({ 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', [FILE]: text }).graph(uxp);
    const tree = new FsTree(workspace.root, false);
    return { actions: await Workspace.versionActions(UxpVersionActions, { tree, graph, project: 'com.example.panel', release: readNxJson(workspace.root).release }), file: FILE, tree };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp version actions', () => {
    const propTree = createTreeWithEmptyWorkspace();
    propTree.write(FILE, manifestText('1.0.0'));
    const initialized = Workspace.versionActions(UxpVersionActions, { tree: propTree, graph: GRAPH, project: 'com.example.panel' });

    effect.prop(
        'rewrites the version preserving tabs and formatting, reading back the exact version it wrote',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const actions = yield* Effect.promise(() => initialized);
            propTree.write(FILE, manifestText('1.0.0'));

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, version));

            assert.deepStrictEqual([propTree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [manifestText(version), { currentVersion: version, manifestPath: FILE }]);
        }),
        { arbitrary: { seed: 42_003 } },
    );

    it.for(['1.1.0-beta.0', '1.1.0+build.1'])('refuses unsupported version %s without modifying the manifest', async (invalid, { workspace }) => {
        const initial = manifestText('1.0.0');
        const { actions, file, tree } = await versioned(workspace, initial);

        await expect(actions.updateProjectVersion(tree, invalid)).rejects.toThrow(`${file}: mismatch (field version, expected major.minor.patch, actual ${invalid})`);
        expect(tree.read(file, 'utf-8')).toBe(initial);
    });

    it('refuses to version a manifest whose version a duplicate key shadows, writing nothing', async ({ workspace }) => {
        const input = '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.0.0", "version": "5.5.5", "host": { "app": "PS", "minVersion": "24.0.0" } }';
        const { actions, file, tree } = await versioned(workspace, input);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${file}: mismatch (field version, expected 1.1.0, actual 5.5.5)`);
        expect(tree.read(file, 'utf-8')).toBe(input);
    });

    it('returns null from readCurrentVersionFromRegistry because Adobe has no read API', async ({ workspace }) => {
        const { actions, tree } = await versioned(workspace, manifestText('1.0.0'));
        const registry = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(registry?.currentVersion).toBeNull();
    });
});
