import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { effect } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import blender from '@rasm/nx-blender';
import BlenderVersionActions from '@rasm/nx-blender/version-actions';
import { releasePublish } from '@rasm/nx/executors/release-publish';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { FsTree } from 'nx/src/generators/tree';
import { assert, describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE = 'tools/blender_manifest.toml';
const PROJECT = 'marker_tools';
const GRAPH: ProjectGraph = { nodes: { [PROJECT]: { name: PROJECT, type: 'app', data: { root: 'tools' } } }, dependencies: {} };
const RENDER = (version: string, extra = '') => `# Marks points\nschema_version = "1.0.0"\nid = "${PROJECT}"\nversion = "${version}"  # bumped by nx release\nname = "Marker Tools"\n${extra}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (workspace: Workspace, text: string) {
    const graph = yield* Effect.promise(() =>
        workspace
            .write({
                'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
                [FILE]: text,
            })
            .graph(blender),
    );
    const tree = new FsTree(workspace.root, false);
    const actions = yield* Effect.promise(() => Workspace.versionActions(BlenderVersionActions, { tree, graph, project: PROJECT, release: readNxJson(workspace.root).release }));
    return { actions, tree };
});

const packArchive = (workspace: Workspace, archive: string, manifestText: string) => {
    workspace.write({ [join(dirname(archive), 'blender_manifest.toml')]: manifestText });
    execFileSync(...workspace.spawned('zip', ['--quiet', basename(archive), 'blender_manifest.toml'], { cwd: join(workspace.root, dirname(archive)) }));
    workspace.remove(join(dirname(archive), 'blender_manifest.toml'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('store', ({}) => {
        const answers = new Map<string, Response>();
        vi.stubGlobal('fetch', (input: string | URL | Request, init?: RequestInit) => {
            const request = new Request(input, init);
            const key = `${request.method} ${request.url}`;
            return Promise.resolve(answers.get(key)?.clone() ?? Response.json({ error: `${key} is unknown` }, { status: 404 }));
        });
        return answers;
    });

describe('@rasm/nx-blender/version-actions', () => {
    effect.prop(
        'patches version in blender_manifest.toml preserving comments and reads back the exact version written',
        { parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ parts }) {
            const next = parts.join('.');
            const tree = createTreeWithEmptyWorkspace();
            tree.write(FILE, RENDER('1.0.0'));
            const actions = yield* Effect.promise(() => Workspace.versionActions(BlenderVersionActions, { tree, graph: GRAPH, project: PROJECT }));

            yield* Effect.promise(() => actions.updateProjectVersion(tree, next));

            assert.deepStrictEqual([tree.read(FILE, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [RENDER(next), { currentVersion: next, manifestPath: FILE }]);
        }),
    );

    test('reads highest matching version from extensions.blender.org per archive platform and notes hand-submission when unlisted', async ({ workspace, store }) => {
        const { actions, tree } = await Effect.runPromise(inferred(workspace, RENDER('1.2.3', 'platforms = ["linux-x64", "macos-arm64"]\n')));
        packArchive(workspace, 'out/marker_tools-1.2.3-linux_x64.zip', RENDER('1.2.3', 'platforms = ["linux-x64"]\n'));
        packArchive(workspace, 'out/marker_tools-1.2.3-macos_arm64.zip', RENDER('1.2.3', 'platforms = ["macos-arm64"]\n'));
        store.set(
            'GET https://extensions.blender.org/api/v1/extensions/',
            Response.json({
                data: [
                    { id: PROJECT, version: '1.2.2', platforms: ['linux-x64', 'macos-arm64'] },
                    { id: PROJECT, version: '1.2.3', platforms: ['linux-x64'] },
                ],
            }),
        );

        const linux = await actions.readCurrentVersionFromRegistry(tree, { file: 'out/marker_tools-1.2.3-linux_x64.zip' });
        const macos = await actions.readCurrentVersionFromRegistry(tree, { file: 'out/marker_tools-1.2.3-macos_arm64.zip' });

        store.set('GET https://extensions.blender.org/api/v1/extensions/', Response.json({ data: [] }));
        const unlisted = await actions.readCurrentVersionFromRegistry(tree, { file: 'out/marker_tools-1.2.3-linux_x64.zip' });

        expect(linux?.currentVersion).toBe('1.2.3');
        expect(macos?.currentVersion).toBe('1.2.2');
        expect(unlisted?.currentVersion).toBeNull();
        expect(unlisted?.logText).toContain('https://extensions.blender.org/submit/');
    });

    test('refuses a corrupt archive whose blender_manifest.toml does not decode and distinguishes non-zip archives', async ({ workspace }) => {
        const { actions, tree } = await Effect.runPromise(inferred(workspace, RENDER('1.2.3')));
        packArchive(workspace, 'out/marker_tools-1.2.3.zip', 'id = "torn\n');
        workspace.write({ 'out/not-a-zip.zip': 'plain text bytes' });

        await expect(actions.readCurrentVersionFromRegistry(tree, { file: join(workspace.root, 'out/marker_tools-1.2.3.zip') })).rejects.toThrow(/marker_tools-1\.2\.3\.zip\/blender_manifest\.toml: undecodable/u);
        await expect(actions.readCurrentVersionFromRegistry(tree, { file: 'out/not-a-zip.zip' })).rejects.toThrow(/unexpected signature/u);
    });

    test('integrates with @rasm/nx:release-publish to skip published archives, upload unpublished ones, and gate on HEAD tags and credentials', async ({ workspace, store, log }) => {
        const curlLog = join(workspace.root, 'curl.log');
        Workspace.prependPath(join(workspace.root, '.bin'), { curl: `printf '%s\\n' "$*" >> "${curlLog}"` });
        vi.stubEnv('BLENDER_EXTENSIONS_TOKEN', 'secret-token');
        workspace
            .install(import.meta.resolve('@rasm/nx-blender/package.json'))
            .install(import.meta.resolve('@rasm/nx/package.json'))
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\n*.zip\n*.log\n',
                'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
                [FILE]: RENDER('1.2.3', 'platforms = ["linux-x64", "macos-arm64"]\n'),
            });
        packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3-linux_x64.zip', RENDER('1.2.3', 'platforms = ["linux-x64"]\n'));
        packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3-macos_arm64.zip', RENDER('1.2.3', 'platforms = ["macos-arm64"]\n'));
        const graph = await workspace.graph(blender, { outputPath: '.artifacts/blender/{projectName}' });

        const git = workspace.committed();
        await workspace.execute(releasePublish, { graph, project: PROJECT, target: 'nx-release-publish' });

        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped marker_tools: no tag at HEAD$/u));

        git('tag', '--annotate', `${PROJECT}@1.2.3`, '--message', `${PROJECT}@1.2.3`);
        store.set(
            'GET https://extensions.blender.org/api/v1/extensions/',
            Response.json({
                data: [
                    { id: PROJECT, version: '1.2.3', platforms: ['linux-x64'] },
                    { id: PROJECT, version: '1.2.2', platforms: ['macos-arm64'] },
                ],
            }),
        );

        await workspace.execute(releasePublish, { graph, project: PROJECT, target: 'nx-release-publish' });

        const uploaded = readFileSync(curlLog, 'utf-8').trim().split('\n');

        expect(uploaded).toHaveLength(1);
        expect(uploaded[0]).toContain('marker_tools-1.2.3-macos_arm64.zip');
        expect(uploaded[0]).toContain('https://extensions.blender.org/api/v1/extensions/marker_tools/versions/upload/');
    });
});
