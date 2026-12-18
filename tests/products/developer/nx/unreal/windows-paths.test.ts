import plugin from '@rasm/nx-unreal';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('states every root, input, output, and option as a workspace-relative posix path', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'products/engines/Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'products/games/Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../../engines/Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }, { "Name": "Tools", "Enabled": true }] }\n',
            'products/games/Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3" }\n',
            'products/plugins/Tools/Tools.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "2.0.0" }\n',
        })
        .graph(plugin);

    expect(Workspace.unportable(graph)).toStrictEqual([]);
    expect(Record.keys(Record.filter(graph.nodes, ({ data }) => Formatter.formatJson(data.targets).includes(workspace.root)))).toStrictEqual([]);
});
