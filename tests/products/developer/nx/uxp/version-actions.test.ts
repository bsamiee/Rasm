import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import uxp from '@rasm/nx-uxp';
import UxpVersionActions from '@rasm/nx-uxp/version-actions';
import { versionActions, type Workspace, it as workspaced } from '@rasm/testing/nx';
import { Effect, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = 'panel/manifest.json';
const GRAPH: ProjectGraph = { nodes: { 'com.example.panel': { name: 'com.example.panel', type: 'app', data: { root: 'panel' } } }, dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifestText = (version: string) => `{\n\t"manifestVersion": 5,\n\t"id": "com.example.panel",\n\t"name": "Panel",\n\t"version": "${version}",\n\t"host": { "app": "PS", "minVersion": "24.0.0" }\n}\n`;

const inferred = Effect.fnUntraced(function* (workspace: Workspace, text: string) {
    const graph = yield* Effect.promise(() => workspace.write({ 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }', [FILE]: text }).graph(uxp));
    const tree = new FsTree(workspace.root, false);
    const actions = yield* Effect.promise(() => versionActions(UxpVersionActions, tree, graph, 'com.example.panel', readNxJson(workspace.root).release));
    return { actions, file: FILE, tree };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend(
    'versioned',
    ({ workspace }) =>
        (text: string) =>
            Effect.runPromise(inferred(workspace, text)),
);

describe('@rasm/nx-uxp version actions', () => {
    effect.prop(
        'rewrites the version preserving tabs and formatting, reading back the exact version it wrote',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const tree = createTreeWithEmptyWorkspace();
            tree.write(FILE, manifestText('1.0.0'));
            const actions = yield* Effect.promise(() => versionActions(UxpVersionActions, tree, GRAPH, 'com.example.panel'));

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifestText(version), { currentVersion: version, manifestPath: FILE }]);
        }),
    );

    it.for(['1.1.0-beta.0', '1.1.0+build.1'])('refuses unsupported version %s without modifying the manifest', async (invalid, { versioned }) => {
        const initial = manifestText('1.0.0');
        const { actions, file, tree } = await versioned(initial);

        await expect(actions.updateProjectVersion(tree, invalid)).rejects.toThrow(`${file} takes a major.minor.patch version alone, not ${invalid}`);
        expect(tree.read(file, 'utf-8')).toBe(initial);
    });

    it('refuses to version a manifest whose version a duplicate key shadows, writing nothing', async ({ versioned }) => {
        const input = '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.0.0", "version": "5.5.5", "host": { "app": "PS", "minVersion": "24.0.0" } }';
        const { actions, file, tree } = await versioned(input);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${file} states version 5.5.5 once 1.1.0 is written`);
        expect(tree.read(file, 'utf-8')).toBe(input);
    });

    it('returns null from readCurrentVersionFromRegistry because Adobe has no read API', async ({ versioned }) => {
        const { actions, tree } = await versioned(manifestText('1.0.0'));
        const registry = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(registry?.currentVersion).toBeNull();
    });
});
