import plugin from '@rasm/nx-unreal';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const serializeError = (error: unknown): never => {
    throw new Error(JSON.stringify(error, (_, value: unknown) => (Error.isError(value) ? { ...value, message: value.message } : value)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal projects and metadata', () => {
    it('skips installed engine plugins and infers metadata.platforms, engines, hostTypes, and zero fabricated tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
                'Engine/Plugins/Bundled/Bundled.uplugin': '{ "FileVersion": 3, "VersionName": "1.0.0", "Installed": true }',
                'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "MacOnly", "Enabled": true }, { "Name": "Draft", "Enabled": true }] }',
                'Game/Plugins/MacOnly/MacOnly.uplugin': JSON.stringify({
                    FileVersion: 3,
                    Version: 1,
                    VersionName: '1.2.3',
                    Modules: [{ Name: 'MacOnlyRuntime', Type: 'Runtime', PlatformAllowList: ['Mac'] }],
                    nx: { packages: { 'Source/ThirdParty/Native': { project: 'native_lib', target: 'install', configuration: 'unreal' } } },
                }),
                'Game/Plugins/Draft/Draft.uplugin': '{ "FileVersion": 3, "Version": 1 }',
                'libs/native/project.json': '{ "name": "native_lib" }',
            })
            .graph(plugin, { outputPath: '.artifacts/unreal/{projectName}' });

        expect({
            names: Record.keys(graph.nodes).toSorted(),
            gameTargets: Record.keys(graph.nodes['Game']?.data.targets ?? {}).toSorted(),
            macOnlyTargets: Record.keys(graph.nodes['MacOnly']?.data.targets ?? {}).toSorted(),
            draftTargets: Record.keys(graph.nodes['Draft']?.data.targets ?? {}).toSorted(),
            nativeEdges: graph.dependencies['MacOnly']?.map(({ target }) => target).toSorted(),
        }).toStrictEqual({
            names: ['Draft', 'Game', 'MacOnly', 'native_lib'],
            gameTargets: ['build', 'check', 'clean', 'typegen'],
            macOnlyTargets: ['attach', 'build', 'check', 'clean', 'install', 'pack', 'test'],
            draftTargets: ['build', 'check', 'clean', 'install', 'pack', 'test'],
            nativeEdges: ['native_lib'],
        });
        expect(graph.nodes['Game']?.data).toMatchObject({
            tags: [],
            metadata: { technologies: ['unreal'], platforms: ['darwin', 'linux'], engines: ['5.6'] },
        });
        expect(graph.nodes['MacOnly']?.data).toMatchObject({
            tags: ['release'],
            metadata: { technologies: ['unreal'], platforms: ['darwin'], engines: ['5.6'], hostTypes: ['Runtime'] },
            release: { version: { versionActions: '@rasm/nx-unreal/version-actions', versionActionsOptions: { manifest: 'MacOnly.uplugin' } } },
        });
        expect(graph.nodes['Draft']?.data.tags).toStrictEqual([]);
    });

    it('infers metadata.engines from EngineAssociation and EngineVersion even when no engine is installed on disk', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "UE_5.7", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
                'Game/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0", "EngineVersion": "5.6.0" }',
            })
            .graph(plugin);

        expect(graph.nodes['Game']?.data.metadata).toMatchObject({ engines: ['5.7'] });
        expect(graph.nodes['Marker']?.data.metadata).toMatchObject({ engines: ['5.6', '5.7'] });
    });

    it('installs each plugin a chain of plugins enables into the project loading the first and propagates target name overrides', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Lights", "Enabled": true }] }',
                'Game/Plugins/Lights/Lights.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3", "Plugins": [{ "Name": "Shared", "Enabled": true }] }',
                'Shared/Shared.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0", "Plugins": [{ "Name": "Core", "Enabled": true }] }',
                'Core/Core.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0" }',
            })
            .graph(plugin, { buildTargetName: 'compile', installTargetName: 'stage', packTargetName: 'bundle', attachTargetName: 'upload' });

        expect(['Shared', 'Core'].map((name) => graph.nodes[name]?.data.targets?.['stage'])).toMatchObject([{ options: { users: ['Game/Game.uproject'] } }, { options: { users: ['Game/Game.uproject'] } }]);
        expect(graph.nodes['Lights']?.data.targets?.['upload']?.dependsOn).toStrictEqual(['bundle']);
        expect(graph.nodes['Lights']?.data.targets?.['test']?.dependsOn).toStrictEqual(['stage']);
    });

    it('invalidates cached plugin nodes when a new enabling host project is added, escapes bracket paths, and rejects empty outputPath or target names', async ({ workspace }) => {
        const base = {
            'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
            'games[1]/Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }',
            'games[1]/Plugins/Marker/Marker.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.0.0" }',
        };
        const first = await workspace.write(base).graph(plugin);
        const second = await workspace.write({ 'games[2]/Other/Other.uproject': '{ "FileVersion": 3, "EngineAssociation": "../../Engine", "Plugins": [{ "Name": "Marker", "Enabled": true }] }' }).graph(plugin);

        expect(first.nodes['Marker']?.data.targets?.['build']?.outputs).toStrictEqual(['{workspaceRoot}/games[1]/Plugins/Marker/Saved/package']);
        expect(first.nodes['Marker']?.data.targets?.['build']?.inputs).toContain(String.raw`{workspaceRoot}/games\[1\]/Plugins/Marker/**/*`);
        expect(second.nodes['Marker']?.data.targets?.['install']?.options).toMatchObject({ users: ['games[1]/Game/Game.uproject', 'games[2]/Other/Other.uproject'] });
        await expect(workspace.graph(plugin, { outputPath: '' }).catch(serializeError)).rejects.toThrow(/outputPath/u);
        await expect(workspace.graph(plugin, { buildTargetName: '' }).catch(serializeError)).rejects.toThrow(/buildTargetName/u);
    });

    it('refuses a malformed descriptor, naming the file', async ({ workspace }) => {
        const pending = workspace.write({ 'Broken/Broken.uplugin': '{ bad' }).graph(plugin);

        await expect(pending).rejects.toSatisfy(refused(/^Broken\/Broken\.uplugin does not decode/u));
    });

    it('handles {workspaceRoot} outputPath without double-prefixing, empty platforms for Windows-only plugins, and non-releasable empty VersionName', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n',
                'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "WinOnly", "Enabled": true }] }',
                'Game/Plugins/WinOnly/WinOnly.uplugin': JSON.stringify({
                    FileVersion: 3,
                    Version: 1,
                    VersionName: '',
                    Modules: [{ Name: 'WinOnlyRuntime', Type: 'Runtime', PlatformAllowList: ['Win64'] }],
                }),
            })
            .graph(plugin, { outputPath: '{workspaceRoot}/.artifacts/unreal/{projectName}' });

        expect(graph.nodes['WinOnly']?.data).toMatchObject({
            tags: [],
            metadata: { technologies: ['unreal'], platforms: [] },
        });
        expect(graph.nodes['WinOnly']?.data.targets?.['attach']).toBeUndefined();
        expect(graph.nodes['WinOnly']?.data.targets?.['build']?.outputs).toStrictEqual(['{workspaceRoot}/.artifacts/unreal/WinOnly/package']);
        expect(graph.nodes['WinOnly']?.data.targets?.['build']?.options).toMatchObject({ package: '.artifacts/unreal/WinOnly/package' });
    });
});
