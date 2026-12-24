import plugin from '@rasm/nx-unreal';
import { unreal } from '@rasm/nx-unreal/executors/unreal/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const }));

const { it } = Workspace;

const descriptor = (fields: object = {}) => Formatter.formatJson({ FileVersion: 3, ...fields });
const enabling = (EngineAssociation: string, ...plugins: readonly string[]) => descriptor({ EngineAssociation, Plugins: plugins.map((Name) => ({ Name, Enabled: true })) });
const releaseDescriptor = descriptor({ Version: 1, VersionName: '1.0.0' });

// --- [TESTS] ---------------------------------------------------------------------------

describe('build', () => {
    it.for([
        {
            case: 'the Binaries folders of a project and of its AdditionalPluginDirectories',
            files: { 'games/Game/Game.uproject': descriptor({ EngineAssociation: '../Engine', AdditionalPluginDirectories: ['../Shared'] }), 'games/Game/Binaries/Mac/Game.dylib': 'library', 'games/Shared/Lights/Binaries/Mac/Lights.dylib': 'library', 'games/Shared/Lights/Source/Lights.cpp': 'source' },
            project: 'Game',
            cached: ['games/Game/Binaries/Mac/Game.dylib', 'games/Shared/Lights/Binaries/Mac/Lights.dylib'],
        },
        {
            case: 'the package of a plug-in in a folder whose name holds glob characters',
            files: { 'games[1]/Game/Game.uproject': enabling('../../Engine', 'Marker'), 'games[1]/Plugins/Marker/Marker.uplugin': releaseDescriptor, 'games[1]/Plugins/Marker/Saved/package/5.6/Marker/Binaries/Mac/Marker.dylib': 'library', 'games[1]/Plugins/Marker/Source/Marker.cpp': 'source' },
            project: 'Marker',
            cached: ['games[1]/Plugins/Marker/Saved/package/5.6/Marker/Binaries/Mac/Marker.dylib'],
        },
    ])('caches $case and no source', async ({ files, project, cached }, { workspace }) => {
        const graph = await workspace.write(files).graph(plugin);

        expect([...workspace.cached({ graph, project, target: 'build' })].toSorted()).toStrictEqual(cached);
    });

    it('builds a project after installing each enabled plug-in from outside it, and links none it disables', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Game/Game.uproject': descriptor({ EngineAssociation: '../Engine', Plugins: Record.collect({ Marker: true, Tools: true, Retired: false }, (Name, Enabled) => ({ Name, Enabled })) }),
                'Game/Plugins/Marker/Marker.uplugin': releaseDescriptor,
                'Game/Plugins/Retired/Retired.uplugin': releaseDescriptor,
                'plugins/Tools/Tools.uplugin': releaseDescriptor,
            })
            .graph(plugin);

        const { dependencies } = createTaskGraph(graph, {}, ['Game'], ['build'], undefined, {});

        expect(graph.dependencies['Game']?.map(({ target }) => target).toSorted()).toStrictEqual(['Marker', 'Tools']);
        expect(dependencies['Game:build']?.map(({ id }) => id)).toStrictEqual(['Tools:install']);
    });
});

describe('native packages', () => {
    it('installs one prefix per engine release for every plug-in stating the project, before each compile that reads it', async ({ workspace }) => {
        const native = { nx: { packages: { 'Source/ThirdParty/Native': { root: 'libs/native' } } } };
        const graph = await workspace
            .write({
                'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6 }',
                'libs/native/project.json': '{ "name": "native_lib" }',
                'libs/native/CMakePresets.json': '{ "version": 10 }',
                'Game/Game.uproject': enabling('../Engine', 'Lights', 'Tools'),
                'Later/Later.uproject': enabling('5.7', 'Tools'),
                'Game/Plugins/Lights/Lights.uplugin': descriptor(native),
                'plugins/Tools/Tools.uplugin': descriptor(native),
            })
            .graph(plugin);

        const { dependencies } = createTaskGraph(graph, {}, ['Game', 'Lights', 'Tools'], ['build'], undefined, {});

        expect(Record.keys(Record.filter(graph.nodes['native_lib']?.data.targets ?? {}, (_, target) => target.startsWith('install--')))).toStrictEqual(['install--unreal-5.6', 'install--unreal-5.7']);
        expect(['Game', 'Lights', 'Tools'].map((project) => dependencies[`${project}:build`]?.map(({ id }) => id).filter((id) => id.startsWith('native_lib')))).toStrictEqual([['native_lib:install--unreal-5.6'], ['native_lib:install--unreal-5.6'], ['native_lib:install--unreal-5.6', 'native_lib:install--unreal-5.7']]);
    });
});

describe('install', () => {
    it('installs each plug-in a chain of plug-ins enables into the project that enables the first', async ({ workspace }) => {
        const graph = await workspace
            .write({ 'Game/Game.uproject': enabling('../Engine', 'Lights'), 'Game/Plugins/Lights/Lights.uplugin': descriptor({ Plugins: [{ Name: 'Shared', Enabled: true }] }), 'Shared/Shared.uplugin': descriptor({ Plugins: [{ Name: 'Core', Enabled: true }] }), 'Core/Core.uplugin': descriptor() })
            .graph(plugin);

        const users = await Promise.all(['Shared', 'Core'].map((project) => workspace.targetOptions(unreal.options, { graph, project, target: 'install' })));

        expect(users.map(({ users: each }) => each)).toStrictEqual([['Game/Game.uproject'], ['Game/Game.uproject']]);
    });

    it('installs a plug-in into a project that comes to enable it after an earlier graph', async ({ workspace }) => {
        const previous = await workspace.write({ 'Game/Game.uproject': enabling('../Engine', 'Marker'), 'plugins/Marker/Marker.uplugin': releaseDescriptor }).graph(plugin);
        const graph = await workspace.write({ 'Other/Other.uproject': enabling('../Engine', 'Marker') }).graph(plugin, undefined, previous);

        const { users } = await workspace.targetOptions(unreal.options, { graph, project: 'Marker', target: 'install' });

        expect(users).toStrictEqual(['Game/Game.uproject', 'Other/Other.uproject']);
    });
});

describe('release', () => {
    it.for([
        { versionName: '1.2.3', engine: { MajorVersion: 5, MinorVersion: 6 }, released: true },
        { versionName: '1.2.3', engine: {}, released: false },
        { versionName: '', engine: { MajorVersion: 5, MinorVersion: 6 }, released: false },
        { versionName: undefined, engine: { MajorVersion: 5, MinorVersion: 6 }, released: false },
    ])('releases and attaches a plug-in of VersionName $versionName beside engine $engine: $released', async ({ versionName, engine, released }, { workspace }) => {
        const { nodes } = await workspace.write({ 'Engine/Engine/Build/Build.version': Formatter.formatJson(engine), 'Game/Game.uproject': enabling('../Engine', 'Lights'), 'Game/Plugins/Lights/Lights.uplugin': descriptor({ Version: 1, VersionName: versionName }) }).graph(plugin);

        const { release, targets = {} } = nodes['Lights']?.data ?? {};

        expect([release !== undefined, Record.has(targets, 'attach')]).toStrictEqual([released, released]);
    });
});
