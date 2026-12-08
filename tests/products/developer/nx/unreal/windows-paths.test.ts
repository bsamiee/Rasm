import plugin from '@rasm/nx-unreal';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Option, Record, Schema, String } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});
vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { 'products/engines/Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n' };
const FILES = {
    'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
    'package.json': '{ "name": "repo" }',
    'products/games/Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../../engines/Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }, { "Name": "Tools", "Enabled": true }, { "Name": "Retired", "Enabled": false }] }\n',
    'products/games/Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3" }\n',
    'products/games/Game/Plugins/Retired/Retired.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "0.9.0" }\n',
    'products/plugins/Tools/Tools.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "2.0.0" }\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const Built = Schema.Struct({ descriptor: Schema.String, hosts: Schema.Array(Schema.String) });
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal under Windows path separators', () => {
    it('states every root, input, and output as a workspace-relative POSIX path with zero machine paths', async ({ workspace }) => {
        const graph = await workspace.write({ ...FILES, ...ENGINE }).graph(plugin);
        const leaked = Record.keys(Record.filter(graph.nodes, ({ data }) => Schema.encodeOption(Json)(data.targets).pipe(Option.exists(String.includes(workspace.root)))));

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['Game', 'Marker', 'Retired', 'Tools']);
        expect(leaked).toStrictEqual([]);
    });

    it('builds a nested project after installing external enabled plugins and links only enabled plugins', async ({ workspace }) => {
        const graph = await workspace.write({ ...FILES, ...ENGINE }).graph(plugin);
        const stated = Record.filterMap(graph.nodes, ({ data }) => Schema.decodeUnknownResult(Built)(data.targets?.['build']?.options));
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['Game'], targets: ['build'] });

        expect([graph.dependencies['Game']?.map(({ target }) => target).toSorted(), stated, dependencies['Game:build']?.map(({ id }) => id)]).toStrictEqual([
            ['Marker', 'Tools'],
            {
                Game: { descriptor: 'products/games/Game/Game.uproject', hosts: ['products/games/Game/Game.uproject'] },
                Marker: { descriptor: 'products/games/Game/Plugins/Marker/Marker.uplugin', hosts: ['products/games/Game/Game.uproject'] },
                Tools: { descriptor: 'products/plugins/Tools/Tools.uplugin', hosts: ['products/games/Game/Game.uproject'] },
            },
            ['Tools:install'],
        ]);
    });
});
