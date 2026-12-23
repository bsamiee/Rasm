import plugin from '@rasm/nx-unreal';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const }));

const { it } = Workspace;
const ENGINE = { 'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n' };
const enabling = (plugins: readonly string[], EngineAssociation = '../Engine') => Formatter.formatJson({ FileVersion: 3, EngineAssociation, Plugins: plugins.map((Name) => ({ Name, Enabled: true })) });

// --- [TESTS] ---------------------------------------------------------------------------

describe('projects', () => {
    it('infers a project per descriptor, none for a plug-in the engine installs, and links a plug-in to the project of each native package', async ({ workspace }) => {
        const { nodes, dependencies } = await workspace
            .write({
                ...ENGINE,
                'Engine/Plugins/Bundled/Bundled.uplugin': '{ "FileVersion": 3, "VersionName": "1.0.0", "Installed": true }',
                'Game/Game.uproject': enabling(['Lights']),
                'Game/Plugins/Lights/Lights.uplugin': Formatter.formatJson({ FileVersion: 3, Version: 1, nx: { packages: { 'Source/ThirdParty/Native': { root: 'libs/native' } } } }),
                'libs/native/project.json': '{ "name": "native_lib" }',
                'libs/native/CMakePresets.json': '{ "version": 10 }',
            })
            .graph(plugin);

        expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual({ Game: 'Game', Lights: 'Game/Plugins/Lights', native_lib: 'libs/native' });
        expect(dependencies['Lights']?.map(({ target }) => target)).toStrictEqual(['native_lib']);
    });

    it('refuses a malformed descriptor, naming the file', async ({ workspace }) => {
        workspace.write({ 'Broken/Broken.uplugin': '{ bad' });

        await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^Broken\/Broken\.uplugin: undecodable/v));
    });

    it('refuses an empty outputPath', async ({ workspace }) => {
        workspace.write({ 'Game/Game.uproject': enabling([]) });

        await expect(workspace.graph(plugin, { outputPath: '' })).rejects.toSatisfy(matchError(/outputPath/v));
    });
});

describe('platforms', () => {
    it.for([
        { modules: [{ Name: 'Runtime', PlatformAllowList: ['Mac'] }], platforms: ['darwin'] },
        { modules: [{ Name: 'Runtime', PlatformAllowList: ['LinuxArm64'] }], platforms: ['linux'] },
        { modules: [{ Name: 'Runtime', PlatformAllowList: ['Win64'] }], platforms: [] },
        { modules: [{ Name: 'Runtime', PlatformDenyList: ['Linux'] }], platforms: ['darwin'] },
        {
            modules: [
                { Name: 'Editor', PlatformAllowList: ['Mac'] },
                { Name: 'Runtime', PlatformAllowList: ['Linux'] },
            ],
            platforms: ['darwin', 'linux'],
        },
        { modules: [], platforms: ['darwin', 'linux'] },
    ])('limits a plug-in whose modules state $modules to $platforms', async ({ modules, platforms }, { workspace }) => {
        const { nodes } = await workspace.write({ ...ENGINE, 'Game/Game.uproject': enabling(['Lights']), 'Game/Plugins/Lights/Lights.uplugin': Formatter.formatJson({ FileVersion: 3, Modules: modules }) }).graph(plugin);

        expect(nodes['Lights']?.data.metadata?.['platforms']).toStrictEqual(platforms);
    });
});

describe('engines', () => {
    it.for([
        { association: '../Engine', files: ENGINE, engineVersion: undefined, game: ['5.6'], lights: ['5.6'] },
        { association: 'UE_5.7', files: {}, engineVersion: undefined, game: ['5.7'], lights: ['5.7'] },
        { association: 'UE_5.7', files: {}, engineVersion: '5.6.0', game: ['5.7'], lights: ['5.6', '5.7'] },
        { association: '../Engine', files: {}, engineVersion: undefined, game: undefined, lights: undefined },
    ])('read $game for a project associated with $association and $lights for a plug-in stating EngineVersion $engineVersion', async ({ association, files, engineVersion, game, lights }, { workspace }) => {
        const { nodes } = await workspace.write({ ...files, 'Game/Game.uproject': enabling(['Lights'], association), 'Game/Plugins/Lights/Lights.uplugin': Formatter.formatJson({ FileVersion: 3, EngineVersion: engineVersion }) }).graph(plugin);

        expect(['Game', 'Lights'].map((name): unknown => nodes[name]?.data.metadata?.['engines'])).toStrictEqual([game, lights]);
    });
});
