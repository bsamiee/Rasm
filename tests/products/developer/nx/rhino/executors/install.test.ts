import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-rhino';
import { installYak } from '@rasm/nx-rhino/executors/install/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));
const MANIFEST = 'name: Arch-Tools\nversion: 0.1.0\nauthors:\n- Suite\ndescription: Rhino arches plug-in\n';
const PACKAGES = 'Library/Application Support/McNeel/Rhinoceros/packages/9.0';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Workspace.it.extend('installing', async ({ workspace }) => {
    vi.stubEnv('HOME', workspace.root);
    vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
    workspace.commands({ yak: `printf '%s\n' "$PWD" "$*" "$HOME" > '${workspace.root}/yak.log'\npackage="$HOME/${PACKAGES}/Arch-Tools"\nmkdir -p "$package/0.1.0"\nprintf '0.1.0\n' > "$package/manifest.txt"\nprintf '%s' '${MANIFEST}' > "$package/0.1.0/manifest.yml"` });
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
        .write({ 'apps/Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0' }), [`${PACKAGES}/arch-tools/0.1.0/old.rhp`]: 'obsolete', 'out/package/.partial.yak': 'hidden' })
        .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });
    await workspace.zip('out/package/arch-tools-0.1.0-rh9_0-mac.yak', { 'manifest.yml': MANIFEST });
    return () => workspace.execute(installYak, { graph, project: 'Arches', target: 'install' });
});

describe('install executor', () => {
    it('installs on darwin under a scratch home, then swaps the package into the folder Rhino reads, whatever its case', async ({ workspace, installing }) => {
        host.platform = 'darwin';

        await expect(installing()).resolves.toStrictEqual({ success: true });

        const [cwd, args, home] = readFileSync(join(workspace.root, 'yak.log'), 'utf-8').split('\n');

        expect([cwd, args, home === workspace.root]).toStrictEqual([join(workspace.root, 'out/package'), 'install ./arch-tools-0.1.0-rh9_0-mac.yak', false]);
        expect([...workspace.files()].filter((file) => file.startsWith(PACKAGES)).toSorted()).toStrictEqual([`${PACKAGES}/arch-tools/0.1.0/manifest.yml`, `${PACKAGES}/arch-tools/manifest.txt`]);
    });

    it('installs on win32 through yak alone, in the home of the user', async ({ workspace, installing }) => {
        host.platform = 'win32';

        await installing();

        expect(readFileSync(join(workspace.root, 'yak.log'), 'utf-8')).toBe(`${join(workspace.root, 'out/package')}\ninstall ./arch-tools-0.1.0-rh9_0-mac.yak\n${workspace.root}\n`);
    });

    it.for([
        { case: 'linux, where Rhino has no package manager', platform: 'linux' as const, files: {}, refusal: /darwin or win32, not linux/v },
        { case: 'a pack output without an archive', platform: 'darwin' as const, files: { 'out/package/arch-tools-0.1.0-rh9_0-mac.yak': null }, refusal: /built Yak archive/v },
        { case: 'a pack output holding the archives of two packages', platform: 'darwin' as const, files: { 'out/package/arch-studio-0.1.0-rh9_0-mac.yak': 'another package' }, refusal: /arch-studio-0\.1\.0-rh9_0-mac\.yak/v },
    ])('refuses $case and installs nothing', async ({ platform, files, refusal }, { workspace, installing }) => {
        host.platform = platform;
        workspace.write(files);

        await expect(installing()).rejects.toSatisfy(matchError(refusal));
        expect([...workspace.files()].filter((file) => file.startsWith(PACKAGES))).toStrictEqual([`${PACKAGES}/arch-tools/0.1.0/old.rhp`]);
    });
});
