import { posix } from 'node:path';
import { assert, it } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import UxpVersionActions from '@rasm/nx-uxp/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema } from 'effect';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = { name: 'com.example.panel', type: 'app', data: { root: 'panel' } } satisfies ProjectGraph['nodes'][string];

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string) => `{\n\t"manifestVersion": 5,\n\t"id": "${PROJECT.name}",\n\t"name": "Panel",\n\t"version": "${version}",\n\t"host": { "app": "PS", "minVersion": "24.0.0" }\n}\n`;
const versioned = async () => {
    const tree = createTreeWithEmptyWorkspace();
    const { name, data } = PROJECT;
    const file = posix.join(data.root, 'manifest.json');
    tree.write(file, manifest('1.0.0'));
    return { tree, file, actions: await Workspace.versionActions(UxpVersionActions, { tree, graph: { nodes: { [name]: PROJECT }, dependencies: {} }, project: name }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.prop(
    'writes any stable version into the version field alone, keeping tabs and layout, and reads it back',
    { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
    Effect.fnUntraced(function* ({ parts }) {
        const version = parts.join('.');
        const { tree, file, actions } = yield* Effect.promise(versioned);

        yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

        assert.deepStrictEqual([tree.read(file, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifest(version), { currentVersion: version, manifestPath: file }]);
    }),
);

it('refuses a prerelease, which UXP versions cannot state, leaving the manifest alone', async () => {
    const { tree, file, actions } = await versioned();

    await expect(actions.updateProjectVersion(tree, '1.1.0-beta.0')).rejects.toThrow(`${file}: mismatch (field version, expected major.minor.patch, actual 1.1.0-beta.0)`);
    expect(tree.read(file, 'utf-8')).toBe(manifest('1.0.0'));
});
