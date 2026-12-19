import { join } from 'node:path';
import { assert, describe, expect, it } from '@effect/vitest';
import type { Tree } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import BlenderVersionActions from '@rasm/nx-blender/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const project = { name: 'marker_tools', type: 'app', data: { root: 'apps/marker' } } as const;
const manifestPath = join(project.data.root, 'blender_manifest.toml');

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, platforms?: readonly string[]) => `# Marks points\nschema_version = "1.0.0"\nid = "${project.name}"\nversion = "${version}"  # moved by nx release\nname = "Marker Tools"\n${platforms === undefined ? '' : `platforms = ${Formatter.formatJson(platforms)}\n`}`;
const configure = (tree: Tree) => Workspace.versionActions(BlenderVersionActions, { tree, graph: { nodes: { [project.name]: project }, dependencies: {} }, project: project.name });

const test = Workspace.it.extend('actions', async ({ workspace }) => {
    const tree = new FsTree(workspace.write({ [manifestPath]: manifest('1.2.3') }).root, false);
    const actions = await configure(tree);
    return { registry: (file: string) => actions.readCurrentVersionFromRegistry(tree, { file }) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('manifest version', () => {
    const tree = createTreeWithEmptyWorkspace();
    tree.write(manifestPath, manifest('1.2.3'));
    const initialized = configure(tree);

    it.effect.prop(
        'writes any release into the version field alone and reads it back',
        { release: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ release }) {
            const version = release.join('.');
            tree.write(manifestPath, manifest('1.2.3'));
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(manifestPath, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [manifest(version), { currentVersion: version, manifestPath }]);
        }),
    );
});

describe('store version', () => {
    const archive = join(project.data.root, `${project.name}.zip`);

    test.for([
        { case: 'a platform covered by a newer release', platforms: ['linux-x64'], version: '1.11.0' },
        { case: 'a platform where SemVer orders 1.10.0 after 1.9.0', platforms: ['macos-arm64'], version: '1.10.0' },
        { case: 'two platforms that one release must cover', platforms: ['linux-x64', 'macos-arm64'], version: '1.10.0' },
        { case: 'a platform covered by no release', platforms: ['windows-x64'], version: null },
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
        await workspace.zip(archive, { 'blender_manifest.toml': manifest('1.2.3', platforms) });

        await expect(actions.registry(archive)).resolves.toMatchObject({ currentVersion: version });
    });

    test('refuses an archive whose manifest is no TOML and a file that is no archive, naming each', async ({ workspace, actions }) => {
        await workspace.zip(archive, { 'blender_manifest.toml': 'id = "torn\n' });
        const plain = join(project.data.root, 'plain.zip');
        workspace.write({ [plain]: 'plain text' });

        await expect(actions.registry(archive)).rejects.toThrow(/marker_tools\.zip\/blender_manifest\.toml: undecodable/v);
        await expect(actions.registry(plain)).rejects.toThrow(/apps\/marker\/plain\.zip: /v);
    });
});
