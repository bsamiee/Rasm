import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import plugin from '@rasm/nx-unreal';
import UnrealVersionActions from '@rasm/nx-unreal/version-actions';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = 'Plugins/Marker/Marker.uplugin';
const GRAPH: ProjectGraph = { nodes: { Marker: { name: 'Marker', type: 'lib', data: { root: 'Plugins/Marker' } } }, dependencies: {} };
const manifestText = (version: string, build = 1) => `{\n    "FileVersion": 3,\n    "Version": ${build},\n    "VersionName": "${version}",\n    "FriendlyName": "Marker"\n}\n`;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const openVersionActions = Effect.fnUntraced(function* (workspace: Workspace, text: string) {
    const graph = yield* Effect.promise(() =>
        workspace
            .write({
                'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
                [FILE]: text,
            })
            .graph(plugin),
    );
    const tree = new FsTree(workspace.root, false);
    const actions = yield* Effect.promise(() => Workspace.versionActions(UnrealVersionActions, { tree, graph, project: 'Marker', release: readNxJson(workspace.root).release }));
    return { actions, tree };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal version actions', () => {
    effect.prop(
        'rewrites VersionName and increments Version cleanly, reading back the version it wrote',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ parts }) {
            const version = parts.join('.');
            const tree = createTreeWithEmptyWorkspace();
            tree.write(FILE, manifestText('1.0.0'));
            const actions = yield* Effect.promise(() => Workspace.versionActions(UnrealVersionActions, { tree, graph: GRAPH, project: 'Marker' }));

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifestText(version, 2), { currentVersion: version, manifestPath: FILE }]);
        }),
    );

    it('inserts Version as 1 when omitted from the manifest without corrupting VersionName', async ({ workspace }) => {
        const omitted = '{\n    "FileVersion": 3,\n    "VersionName": "0.1.0",\n    "FriendlyName": "Marker"\n}\n';
        const { actions, tree } = await Effect.runPromise(openVersionActions(workspace, omitted));

        await actions.updateProjectVersion(tree, '0.2.0');

        expect(Schema.decodeUnknownSync(Json)(tree.read(FILE, 'utf-8'))).toStrictEqual({ FileVersion: 3, Version: 1, VersionName: '0.2.0', FriendlyName: 'Marker' });
        await expect(actions.readCurrentVersionFromSourceManifest(tree)).resolves.toStrictEqual({ currentVersion: '0.2.0', manifestPath: FILE });
    });

    it('refuses shadowed duplicate VersionName keys without writing and returns null from registry read', async ({ workspace }) => {
        const shadowed = '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0", "VersionName": "5.5.5" }';
        const { actions, tree } = await Effect.runPromise(openVersionActions(workspace, shadowed));

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${FILE}: mismatch\nfield: VersionName\nwritten: 1.1.0\nread: 5.5.5`);
        expect(tree.read(FILE, 'utf-8')).toBe(shadowed);
        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
    });

    it('preserves tab indentation and CRLF line endings while refusing shadowed duplicate Version keys', async ({ workspace }) => {
        const tabbed = '{\r\n\t"FileVersion": 3,\r\n\t"Version": 4,\r\n\t"VersionName": "1.0.0",\r\n\t"FriendlyName": "Marker"\r\n}\r\n';
        const { actions, tree } = await Effect.runPromise(openVersionActions(workspace, tabbed));

        await actions.updateProjectVersion(tree, '1.1.0');

        expect(tree.read(FILE, 'utf-8')).toBe('{\r\n\t"FileVersion": 3,\r\n\t"Version": 5,\r\n\t"VersionName": "1.1.0",\r\n\t"FriendlyName": "Marker"\r\n}\r\n');

        const shadowedBuild = '{ "FileVersion": 3, "Version": 1, "Version": 9, "VersionName": "1.0.0" }';
        const second = await Effect.runPromise(openVersionActions(workspace, shadowedBuild));

        await expect(second.actions.updateProjectVersion(second.tree, '1.1.0')).rejects.toThrow(`${FILE}: mismatch\nfield: Version\nwritten: 10\nread: 9`);
    });
});
