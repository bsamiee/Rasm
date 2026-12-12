import { join } from 'node:path';
import plugin from '@rasm/nx-unreal';
import { unreal } from '@rasm/nx-unreal/executors/unreal/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));
const ENGINE = { 'Engine/Engine/Build/Build.version': '{ "MajorVersion": 5, "MinorVersion": 6, "PatchVersion": 0 }\n' };
const FILES = {
    'Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "Plugins": [{ "Name": "Lights", "Enabled": true }] }\n',
    'Game/Plugins/Lights/Lights.uplugin': '{ "FileVersion": 3, "Version": 1, "VersionName": "1.2.3" }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-unreal host platforms', () => {
    it('infers the same target set on every platform with or without the engine present', async ({ workspace }) => {
        const targetNames = async (platform: NodeJS.Platform) => {
            host.platform = platform;
            const { nodes } = await workspace.graph(plugin);
            return Record.map(nodes, ({ data }) => Record.keys(data.targets ?? {}).toSorted());
        };
        workspace.write({ ...FILES, ...ENGINE });
        const engined = await targetNames('darwin');
        workspace.remove(...Record.keys(ENGINE));

        const darwin = await targetNames('darwin');
        const linux = await targetNames('linux');
        const windows = await targetNames('win32');

        expect([darwin, linux, windows]).toStrictEqual([engined, engined, engined]);
        expect(engined).toStrictEqual({
            Game: ['build', 'check', 'clean', 'typegen'],
            Lights: ['attach', 'build', 'check', 'clean', 'install', 'pack', 'test'],
        });
    });

    it('refuses to build Unreal project when associated engine lacks Engine/Build/Build.version', async ({ workspace }) => {
        host.platform = 'darwin';
        const graph = await workspace.write(FILES).graph(plugin);

        await expect(workspace.execute(unreal, { graph, project: 'Game', target: 'build' })).rejects.toThrow(new RegExp(`^${RegExp.escape(join(workspace.root, 'Game/Game.uproject'))}: missing \\(${RegExp.escape(join(workspace.root, 'Engine/Engine/Build/Build.version'))}\\)`, 'u'));
    });
});
