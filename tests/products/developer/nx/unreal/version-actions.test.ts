import { posix } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import UnrealVersionActions from '@rasm/nx-unreal/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = { name: 'Marker', type: 'lib', data: { root: 'Plugins/Marker' } } satisfies ProjectGraph['nodes'][string];

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = async (text: string) => {
    const tree = createTreeWithEmptyWorkspace();
    const { name, data } = PROJECT;
    const file = posix.join(data.root, `${name}.uplugin`);
    tree.write(file, text);
    return { tree, file, actions: await Workspace.versionActions(UnrealVersionActions, { tree, graph: { nodes: { [name]: PROJECT }, dependencies: {} }, project: name }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('VersionName and Version in the .uplugin', () => {
    it.for([
        { case: 'a descriptor stating no Version, which counts from 0', text: '{\n    "FileVersion": 3,\n    "VersionName": "0.1.0",\n    "FriendlyName": "Marker"\n}\n', written: '{\n    "FileVersion": 3,\n    "VersionName": "1.1.0",\n    "FriendlyName": "Marker",\n    "Version": 1\n}\n' },
        { case: 'a descriptor indented by tabs with CRLF line endings', text: '{\r\n\t"FileVersion": 3,\r\n\t"Version": 4,\r\n\t"VersionName": "1.0.0",\r\n\t"FriendlyName": "Marker"\r\n}\r\n', written: '{\r\n\t"FileVersion": 3,\r\n\t"Version": 5,\r\n\t"VersionName": "1.1.0",\r\n\t"FriendlyName": "Marker"\r\n}\r\n' },
    ])('sets VersionName, counts Version up by one, and keeps every other byte of $case', async ({ text, written }) => {
        const { tree, file, actions } = await opened(text);

        await actions.updateProjectVersion(tree, '1.1.0');

        expect([tree.read(file, 'utf-8'), await actions.readCurrentVersionFromSourceManifest(tree)]).toStrictEqual([written, { currentVersion: '1.1.0', manifestPath: file }]);
    });

    it.for([
        { key: 'VersionName', text: '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0", "VersionName": "5.5.5" }', refusal: /mismatch .*actual 5\.5\.5/v },
        { key: 'Version', text: '{ "FileVersion": 3, "Version": 1, "Version": 9, "VersionName": "1.0.0" }', refusal: /mismatch .*expected 10, actual 9/v },
    ])('refuses a descriptor stating $key twice, as the last one wins, and leaves it as it was', async ({ text, refusal }) => {
        const { tree, file, actions } = await opened(text);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(refusal);
        expect(tree.read(file, 'utf-8')).toBe(text);
    });
});
