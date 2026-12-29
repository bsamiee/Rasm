import { assert, it } from '@effect/vitest';
import UxpVersionActions from '@rasm/nx-uxp/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const PROJECT = { name: 'com.example.panel', type: 'app', data: { root: 'panel' } } as const;

const manifest = (version: string) => `{\n\t"manifestVersion": 5,\n\t"id": "${PROJECT.name}",\n\t"name": "Panel",\n\t"version": "${version}",\n\t"host": { "app": "PS", "minVersion": "24.0.0" }\n}\n`;
const versioned = Workspace.manifest(UxpVersionActions, PROJECT, 'manifest.json');

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'writes any stable version into the version field alone, keeping tabs and layout, and reads it back',
    { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
    Effect.fnUntraced(function* ({ parts }) {
        const version = parts.join('.');
        const { file, update } = yield* Effect.promise(() => versioned(manifest('1.0.0')));

        assert.deepStrictEqual(yield* Effect.promise(() => update(version)), [manifest(version), { currentVersion: version, manifestPath: file }]);
    }),
);

it('refuses a prerelease, which UXP versions cannot state, leaving the manifest alone', async () => {
    const { tree, file, actions } = await versioned(manifest('1.0.0'));

    await expect(actions.updateProjectVersion(tree, '1.1.0-beta.0')).rejects.toThrow('panel/manifest.json: mismatch (field version, expected major.minor.patch, actual 1.1.0-beta.0)');
    expect(tree.read(file, 'utf-8')).toBe(manifest('1.0.0'));
});
