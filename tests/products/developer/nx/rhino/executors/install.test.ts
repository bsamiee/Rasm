import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import plugin from '@rasm/nx-rhino';
import { installExecutor } from '@rasm/nx-rhino/executors/install/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [FIXTURES] ------------------------------------------------------------------------

const host = vi.hoisted((): { platform: NodeJS.Platform } => ({ platform: 'darwin' }));

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

const PACKAGES = 'Library/Application Support/McNeel/Rhinoceros/packages/9.0';

const it = Workspace.it.extend('installing', async ({ workspace }) => {
    host.platform = 'darwin';
    vi.stubEnv('HOME', workspace.root);
    vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
    const unpacked = `mkdir -p "$package/0.1.0"\nprintf '0.1.0\n' > "$package/manifest.txt"\ntouch "$package/0.1.0/manifest.yml"`;
    workspace.commands({
        yak: `printf '%s\n' "$1" "$2" "$HOME" > '${workspace.root}/yak.log'\npackage="$HOME/${PACKAGES}/Arch-Tools"\n${unpacked}`,
        pwsh: `printf '%s\n' "$NX_YAK_ARCHIVE" "$NX_YAK_STAGE" > '${workspace.root}/yak.log'\npackage="$NX_YAK_STAGE/Arch-Tools"\n${unpacked}\nprintf '%s\n' '${join(workspace.root, PACKAGES)}'`,
    });
    const hostPlatform = vi.spyOn(process, 'platform', 'get').mockReturnValue('darwin');
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
        .write({ 'apps/Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0' }), [`${PACKAGES}/arch-tools/0.1.0/old.rhp`]: 'obsolete', 'out/package/.partial.yak': 'hidden', 'out/package/arch-tools-0.1.0-rh9_0-any.yak': 'archive' })
        .graph(plugin, { outputPath: 'out/package', source: 'out/publish' })
        .finally(() => hostPlatform.mockRestore());
    return () => workspace.execute(installExecutor, { graph, project: 'Arches', target: 'install' });
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('install executor', () => {
    it('installs on darwin under a scratch home, then swaps the package into the folder Rhino reads, whatever its case', async ({ workspace, installing }) => {
        host.platform = 'darwin';

        await expect(installing()).resolves.toStrictEqual({ success: true });

        const [command, archive, home] = readFileSync(join(workspace.root, 'yak.log'), 'utf-8').split('\n');

        expect([command, archive, home === workspace.root]).toStrictEqual(['install', join(workspace.root, 'out/package/arch-tools-0.1.0-rh9_0-any.yak'), false]);
        expect([...workspace.files()].filter((file) => file.startsWith(PACKAGES)).toSorted()).toStrictEqual([`${PACKAGES}/arch-tools/0.1.0/manifest.yml`, `${PACKAGES}/arch-tools/manifest.txt`]);
    });

    it('installs on win32 into a staging folder and replaces the previous package', async ({ workspace, installing }) => {
        host.platform = 'win32';

        await installing();

        const [archive, stage] = readFileSync(join(workspace.root, 'yak.log'), 'utf-8').split('\n');

        expect([archive, stage === workspace.root]).toStrictEqual([join(workspace.root, 'out/package/arch-tools-0.1.0-rh9_0-any.yak'), false]);
        expect([...workspace.files()].filter((file) => file.startsWith(PACKAGES)).toSorted()).toStrictEqual([`${PACKAGES}/arch-tools/0.1.0/manifest.yml`, `${PACKAGES}/arch-tools/manifest.txt`]);
    });

    it.for([
        { case: 'a pack output without an archive', files: { 'out/package/arch-tools-0.1.0-rh9_0-any.yak': null }, refusal: /dependentTasksOutputFiles of Arches:install from Arches:pack/v },
        { case: 'a pack output holding the archives of two packages', files: { 'out/package/arch-studio-0.1.0-rh9_0-any.yak': 'another package' }, refusal: /arch-studio-0\.1\.0-rh9_0-any\.yak/v },
    ])('refuses $case and installs nothing', async ({ files, refusal }, { workspace, installing }) => {
        workspace.write(files);

        await expect(installing()).rejects.toSatisfy(matchError(refusal));
        expect([...workspace.files()].filter((file) => file.startsWith(PACKAGES))).toStrictEqual([`${PACKAGES}/arch-tools/0.1.0/old.rhp`]);
    });
});
