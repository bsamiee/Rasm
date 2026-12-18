import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import uxp from '@rasm/nx-uxp';
import UxpVersionActions from '@rasm/nx-uxp/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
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

    it('refuses a prerelease version without modifying the manifest', async ({ workspace }) => {
        const initial = manifestText('1.0.0');
        const graph = await workspace.write({ 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', [FILE]: initial }).graph(uxp);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(UxpVersionActions, { tree, graph, project: 'com.example.panel', release: readNxJson(workspace.root).release });

        await expect(actions.updateProjectVersion(tree, '1.1.0-beta.0')).rejects.toThrow(`${FILE}: mismatch (field version, expected major.minor.patch, actual 1.1.0-beta.0)`);
        expect(tree.read(FILE, 'utf-8')).toBe(initial);
    });
});
