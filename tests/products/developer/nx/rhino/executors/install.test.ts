import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-rhino';
import { installYak } from '@rasm/nx-rhino/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('install executor', () => {
    it('installs from the Yak output directory in a single package manager call on darwin and refuses linux', async ({ workspace }) => {
        host.platform = 'darwin';
        const log = join(workspace.root, 'install.log');
        const support = 'Library/Application Support';
        const archive = 'out/package/arch-tools-0.1.0-rh9_0-mac.yak';
        const manifest = 'name: Arch-Tools\nversion: 0.1.0\nauthors:\n- Suite\ndescription: Rhino arches plug-in\n';
        const packageRoot = `${support}/packages/arch-tools/`;
        vi.stubEnv('HOME', workspace.root);
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        workspace.commands({
            yak: `set -e\nprintf '%s\\n' "$PWD" "$*" >> '${log}'\ntest "$HOME" = "$CFFIXED_USER_HOME"\ntest -d "$HOME/${support}"\npackage="$HOME/${support}/packages/Arch-Tools"\nmkdir -p "$package/0.1.0"\nprintf '0.1.0\\n' > "$package/manifest.txt"\nprintf '%s' '${manifest}' > "$package/0.1.0/manifest.yml"`,
        });
        workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .write({
                'apps/Arches/Arches.csproj': '<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <TargetExt>.rhp</TargetExt>\n    <IsPublishable>true</IsPublishable>\n    <Version>0.1.0</Version>\n  </PropertyGroup>\n</Project>\n',
                [`${packageRoot}0.1.0/old.rhp`]: 'obsolete',
            });
        await workspace.zip(archive, { 'manifest.yml': manifest });
        const graph = await workspace.graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).resolves.toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual([join(workspace.root, 'out/package'), 'install ./arch-tools-0.1.0-rh9_0-mac.yak']);
        expect([...workspace.files()].filter((path) => path.startsWith(packageRoot)).toSorted()).toStrictEqual([`${packageRoot}0.1.0/manifest.yml`, `${packageRoot}manifest.txt`]);

        host.platform = 'linux';

        await expect(workspace.execute(installYak, { graph, project: 'Arches', target: 'install' })).rejects.toThrow(/darwin or win32, not linux/v);
    });
});
