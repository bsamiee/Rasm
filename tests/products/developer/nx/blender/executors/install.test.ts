import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { install } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

const machine = vi.hoisted((): { platform: NodeJS.Platform; arch: NodeJS.Architecture } => ({ platform: 'linux', arch: 'x64' }));

vi.mock(import('node:process'), async (actual) => {
    const process = await actual();
    return Object.defineProperties({ ...process }, { platform: { enumerable: true, get: () => machine.platform }, arch: { enumerable: true, get: () => machine.arch } });
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = 'STATUS Installed "marker_tools"';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (version: string, ...platforms: readonly string[]) => `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "${version}"\nplatforms = [${platforms.map((platform) => `"${platform}"`).join(', ')}]\n`;

const test = Workspace.it.extend('installer', async ({ workspace }) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-blender/package.json'))
        .write({ '.gitignore': 'node_modules\n*.zip\n', 'marker/blender_manifest.toml': manifest('1.2.3', 'linux-x64', 'macos-arm64') })
        .graph(blender);
    return {
        reporting: (binary: string, ...lines: readonly string[]) => workspace.commands({ [binary]: [`printf '%s\\n' "$@" > '${join(workspace.root, `${binary}.arguments`)}'`, ...lines.map((line) => `printf '%s\\n' '${line}'`)].join('\n') }),
        received: (binary: string) =>
            readFileSync(join(workspace.root, `${binary}.arguments`), 'utf-8')
                .trim()
                .split('\n'),
        run: (overrides?: object) => workspace.execute(install, { graph, project: 'marker_tools', target: 'install' }, overrides),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('archive choice', () => {
    test.for([
        { platform: 'linux', arch: 'x64', status: 'Installed', archive: 'marker/marker_tools-linux_x64.zip' },
        { platform: 'darwin', arch: 'arm64', status: 'Reinstalled', archive: 'marker/marker_tools-macos_arm64.zip' },
    ] as const)('installs and enables the archive built for $platform $arch', async ({ platform, arch, status, archive }, { workspace, installer }) => {
        Object.assign(machine, { platform, arch });
        await workspace.zip('marker/marker_tools-linux_x64.zip', { 'blender_manifest.toml': manifest('1.2.3', 'linux-x64') });
        await workspace.zip('marker/marker_tools-macos_arm64.zip', { 'blender_manifest.toml': manifest('1.2.3', 'macos-arm64') });
        installer.reporting('blender', `STATUS ${status} "marker_tools"`);

        await installer.run();

        expect(installer.received('blender')).toStrictEqual(['--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', join(workspace.root, archive)]);
    });

    test.for([
        { case: 'another platform', archive: manifest('1.2.3', 'macos-arm64') },
        { case: 'another version', archive: manifest('1.2.2', 'linux-x64') },
        { case: 'another extension', archive: manifest('1.2.3', 'linux-x64').replace('marker_tools', 'other_tools') },
    ])('refuses to install when the one archive holds $case', async ({ archive }, { workspace, installer }) => {
        Object.assign(machine, { platform: 'linux', arch: 'x64' });
        await workspace.zip('marker/marker_tools.zip', { 'blender_manifest.toml': archive });
        installer.reporting('blender', INSTALLED);

        await expect(installer.run()).rejects.toThrow('marker_tools:install: missing (built platform archive)');
        expect(existsSync(join(workspace.root, 'blender.arguments'))).toBe(false);
    });
});

describe('Blender run', () => {
    test.beforeEach(async ({ workspace }) => {
        Object.assign(machine, { platform: 'linux', arch: 'x64' });
        await workspace.zip('marker/marker_tools.zip', { 'blender_manifest.toml': manifest('1.2.3', 'linux-x64') });
    });

    test.for([
        { case: 'reports no status', lines: ['nothing to do'] },
        { case: 'reports another extension installed', lines: ['STATUS Installed "other_tools"'] },
        { case: 'reports an error beside the status', lines: [INSTALLED, 'Error: add-on failed to register'] },
        { case: 'reports a fatal error beside the status', lines: [INSTALLED, 'FATAL_ERROR out of memory'] },
    ])('fails with the output of a Blender that exits 0 and $case', async ({ lines }, { installer }) => {
        installer.reporting('blender', ...lines);

        await expect(installer.run()).rejects.toThrow(`marker_tools.zip: refused (${lines.join('\n')})`);
    });

    test('takes the binary option over BLENDER_BIN', async ({ workspace, installer }) => {
        installer.reporting('environment-blender', INSTALLED);
        installer.reporting('option-blender', INSTALLED);
        vi.stubEnv('BLENDER_BIN', 'environment-blender');

        await installer.run({ blenderBin: 'option-blender' });

        expect(existsSync(join(workspace.root, 'environment-blender.arguments'))).toBe(false);

        await installer.run();

        expect(existsSync(join(workspace.root, 'environment-blender.arguments'))).toBe(true);
    });

    test.for(['-e', '--enable'])('passes one enable flag when the caller forwards %s', async (flag, { installer }) => {
        installer.reporting('blender', INSTALLED);

        await installer.run({ __unparsed__: [flag] });

        expect(installer.received('blender').filter((word) => word === '-e' || word === '--enable')).toStrictEqual([flag]);
    });
});
