import { posix } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import plugin from '@rasm/nx-rhino';
import RhinoVersionActions from '@rasm/nx-rhino/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const GRAPH = { nodes: { Arches: { name: 'Arches', type: 'app', data: { root: 'apps/Arches', release: { version: { versionActionsOptions: { manifests: ['Arches.csproj'] } } } } } }, dependencies: {} } satisfies ProjectGraph;
const MANIFEST = posix.join(GRAPH.nodes.Arches.data.root, ...GRAPH.nodes.Arches.data.release.version.versionActionsOptions.manifests);
const LISTED = Formatter.formatJson(['0.9.0', '0.10.0', '0.10.1-rc.1'].map((version) => ({ version, distributions: [{ filename: `arches-${version}-rh9_0-mac.yak` }] })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const actionsOf = async (text: string, graph: ProjectGraph = GRAPH) => {
    const tree = createTreeWithEmptyWorkspace();
    tree.write(MANIFEST, text);
    return { tree, actions: await Workspace.versionActions(RhinoVersionActions, { tree, graph, project: 'Arches' }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Version in the project file', () => {
    it('rewrites the Version element alone, keeping a byte order mark, and reads it back', async () => {
        const stating = (version: string) => `\uFEFF${rhinoPlugIn({ Version: version })}`;
        const { tree, actions } = await actionsOf(stating('0.2.0-alpha.2'));

        await actions.updateProjectVersion(tree, '0.3.0');

        expect([tree.read(MANIFEST, 'utf-8'), await actions.readCurrentVersionFromSourceManifest(tree)]).toStrictEqual([stating('0.3.0'), { currentVersion: '0.3.0', manifestPath: MANIFEST }]);
    });
});

describe('Yak registry', () => {
    it.for([
        { case: 'the newest semantic version listed, prereleases included', file: undefined, response: () => new Response(LISTED), version: '0.10.1-rc.1' },
        { case: 'the version whose distribution a Windows path names, in any case', file: String.raw`out\ARCHES-0.9.0-RH9_0-MAC.YAK`, response: () => new Response(LISTED), version: '0.9.0' },
        { case: 'no version for an archive no distribution lists', file: 'out/arches-0.9.0-rh9_0-win.yak', response: () => new Response(LISTED), version: undefined },
        { case: 'no version for a package the registry answers 404 for', file: undefined, response: () => new Response(null, { status: 404 }), version: undefined },
    ])('reads $case', async ({ file, response, version }) => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(response());
        const { tree, actions } = await actionsOf(rhinoPlugIn({ Version: '0.1.0' }));

        const read = await actions.readCurrentVersionFromRegistry(tree, file === undefined ? {} : { file });

        expect(read?.currentVersion).toBe(version);
    });

    it('fails where the registry answers 503, which says nothing of the version', async () => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(null, { status: 503 }));
        const { tree, actions } = await actionsOf(rhinoPlugIn({ Version: '0.1.0' }));

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).rejects.toThrow(/503/v);
    });

    it('asks the yakSource of the plugin, without its trailing slashes', async ({ workspace }) => {
        const requested = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(LISTED));
        const graph = await workspace.write({ [MANIFEST]: rhinoPlugIn({ Version: '0.1.0' }) }).graph(plugin, { yakSource: 'https://yak.example.test/rhino///' });
        const { tree, actions } = await actionsOf(rhinoPlugIn({ Version: '0.1.0' }), graph);

        await actions.readCurrentVersionFromRegistry(tree, {});

        expect(requested.mock.calls.map(([input, init]) => new Request(input, init).url)).toStrictEqual(['https://yak.example.test/rhino/versions/Arches']);
    });
});
