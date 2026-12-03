import { createNodes } from '@rasm/nx-distribution';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('host manifests', () => {
    it.for([
        { case: 'a web app manifest', file: 'site/manifest.json', text: '{ "name": "Site", "short_name": "Site", "start_url": "/", "display": "standalone" }' },
        { case: 'a Manifest V2 extension', file: 'legacy/manifest.json', text: '{ "manifest_version": 2, "name": "Legacy", "version": "1.0.0" }' },
        { case: 'a plug-in Unreal installs with the engine', file: 'Engine/Plugins/Bundled/Bundled.uplugin', text: '{ "FileVersion": 3, "VersionName": "1.0.0", "Installed": true }' },
    ])('infers no project from $case', async ({ file, text }, { workspace }) => {
        const graph = await workspace.write({ [file]: text }).graph({ createNodes });

        expect(graph.nodes).toStrictEqual({});
    });

    it('roots a manifest at the workspace root in the root project', async ({ workspace }) => {
        const graph = await workspace.write({ 'manifest.yml': 'name: marker\nversion: 1.2.3\nauthors:\n    - Suite\ndescription: Marks points\n' }).graph({ createNodes });

        expect(graph.nodes['marker']?.data.root).toBe('.');
    });

    it('leaves an extension beside the plug-ins of an Unreal project apart from that project', async ({ workspace }) => {
        const graph = await workspace.write({ 'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine" }', 'Game/Plugins/Web/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }' }).graph({ createNodes });

        expect([graph.dependencies['Game'], Object.keys(graph.nodes['clipper']?.data.targets ?? {}).filter((target) => target.startsWith('install'))]).toStrictEqual([[], ['install', 'install--chrome']]);
    });

    it('refuses a manifest its host format cannot read, naming the file', async ({ workspace }) => {
        const pending = workspace.write({ 'torn/blender_manifest.toml': 'id = "torn\nversion = \n' }).graph({ createNodes });

        await expect(pending).rejects.toSatisfy(refused(/^torn\/blender_manifest\.toml does not decode/u));
    });
});
