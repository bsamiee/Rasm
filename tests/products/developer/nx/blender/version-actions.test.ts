import { assert, describe, expect, it } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import BlenderVersionActions from '@rasm/nx-blender/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = 'apps/marker/blender_manifest.toml';
const ARCHIVE = 'apps/marker/marker_tools.zip';
const GRAPH: ProjectGraph = { nodes: { marker_tools: { name: 'marker_tools', type: 'app', data: { root: 'apps/marker' } } }, dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, extra = '') => `# Marks points\nschema_version = "1.0.0"\nid = "marker_tools"\nversion = "${version}"  # moved by nx release\nname = "Marker Tools"\n${extra}`;

const test = Workspace.it.extend('actions', async ({ workspace }) => {
    const tree = new FsTree(workspace.write({ [FILE]: manifest('1.2.3') }).root, false);
    const actions = await Workspace.versionActions(BlenderVersionActions, { tree, graph: GRAPH, project: 'marker_tools' });
    return { registry: (file: string) => actions.readCurrentVersionFromRegistry(tree, { file }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('manifest version', () => {
    const tree = createTreeWithEmptyWorkspace();
    tree.write(FILE, manifest('1.2.3'));
    const initialized = Workspace.versionActions(BlenderVersionActions, { tree, graph: GRAPH, project: 'marker_tools' });

    it.effect.prop(
        'writes any release into the version field alone and reads it back',
        { release: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ release }) {
            const version = release.join('.');
            tree.write(FILE, manifest('1.2.3'));
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifest(version), { currentVersion: version, manifestPath: FILE }]);
        }),
    );
});

describe('store version', () => {
    test.for([
        { case: 'linux-x64, which a newer release covers', platforms: '["linux-x64"]', version: '1.11.0' },
        { case: 'macos-arm64, ordered by SemVer', platforms: '["macos-arm64"]', version: '1.10.0' },
        { case: 'both platforms, as one release covers both', platforms: '["linux-x64", "macos-arm64"]', version: '1.10.0' },
        { case: 'windows-x64, which no release covers', platforms: '["windows-x64"]', version: null },
    ])('reads the newest listed release for $case', async ({ platforms, version }, { workspace, actions }) => {
        vi.spyOn(globalThis, 'fetch').mockImplementation((input, init) => {
            const { method, url } = new Request(input, init);
            return Promise.resolve(
                method === 'GET' && url === 'https://extensions.blender.org/api/v1/extensions/'
                    ? Response.json({
                          data: [
                              { id: 'marker_tools', version: '1.9.0', platforms: ['linux-x64', 'macos-arm64'] },
                              { id: 'marker_tools', version: '1.10.0', platforms: ['linux-x64', 'macos-arm64'] },
                              { id: 'marker_tools', version: '1.11.0', platforms: ['linux-x64'] },
                              { id: 'other_tools', version: '9.0.0' },
                          ],
                      })
                    : Response.json({ error: `${method} ${url} is unknown` }, { status: 404 }),
            );
        });
        await workspace.zip(ARCHIVE, { 'blender_manifest.toml': manifest('1.2.3', `platforms = ${platforms}\n`) });

        await expect(actions.registry(ARCHIVE)).resolves.toMatchObject({ currentVersion: version });
    });

    test('refuses an archive whose manifest is no TOML and a file that is no archive, naming each', async ({ workspace, actions }) => {
        await workspace.zip(ARCHIVE, { 'blender_manifest.toml': 'id = "torn\n' });
        workspace.write({ 'apps/marker/plain.zip': 'plain text' });

        await expect(actions.registry(ARCHIVE)).rejects.toThrow(/marker_tools\.zip\/blender_manifest\.toml: undecodable/v);
        await expect(actions.registry('apps/marker/plain.zip')).rejects.toThrow(/apps\/marker\/plain\.zip: /v);
    });
});
