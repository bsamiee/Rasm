import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { install } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

const machine = vi.hoisted((): { platform: NodeJS.Platform; arch: NodeJS.Architecture } => ({ platform: 'linux', arch: 'x64' }));

vi.mock(import('node:process'), async (actual) => {
    const process = await actual();
    return Object.defineProperties({ ...process }, { platform: { enumerable: true, get: () => machine.platform }, arch: { enumerable: true, get: () => machine.arch } });
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = 'STATUS Installed "marker_tools"';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (platforms: readonly string[], { version = '1.2.3', id = 'marker_tools' } = {}) => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\nplatforms = ${Formatter.formatJson(platforms)}\n`;

const test = Workspace.it.extend('installer', async ({ workspace }) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-blender/package.json'))
        .write({ '.gitignore': 'node_modules\n*.zip\n', 'marker/blender_manifest.toml': manifest(['linux-x64', 'macos-arm64']) })
        .graph(blender);
    return {
        reporting: (lines: readonly string[] = [INSTALLED], binary = 'blender') => workspace.commands({ [binary]: [`printf '%s\\n' "$@" > '${join(workspace.root, `${binary}.arguments`)}'`, ...lines.map((line) => `printf '%s\\n' '${line}'`)].join('\n') }),
        received: (binary = 'blender') =>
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
        await Promise.all(Object.entries({ linux_x64: 'linux-x64', macos_arm64: 'macos-arm64' }).map(([suffix, supported]) => workspace.zip(`marker/marker_tools-${suffix}.zip`, { 'blender_manifest.toml': manifest([supported]) })));
        installer.reporting([`STATUS ${status} "marker_tools"`]);

        await installer.run();

        expect(installer.received()).toStrictEqual(['--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', join(workspace.root, archive)]);
    });

    test.for([
        { case: 'another platform', archive: manifest(['macos-arm64']) },
        { case: 'another version', archive: manifest(['linux-x64'], { version: '1.2.2' }) },
        { case: 'another extension', archive: manifest(['linux-x64'], { id: 'other_tools' }) },
    ])('refuses to install when the one archive holds $case', async ({ archive }, { workspace, installer }) => {
        Object.assign(machine, { platform: 'linux', arch: 'x64' });
        await workspace.zip('marker/marker_tools.zip', { 'blender_manifest.toml': archive });
        installer.reporting();

        await expect(installer.run()).rejects.toThrow('marker_tools:install: missing (built platform archive)');
        expect(existsSync(join(workspace.root, 'blender.arguments'))).toBe(false);
    });
});

describe('Blender run', () => {
    test.beforeEach(async ({ workspace }) => {
        Object.assign(machine, { platform: 'linux', arch: 'x64' });
        await workspace.zip('marker/marker_tools.zip', { 'blender_manifest.toml': manifest(['linux-x64']) });
    });

    test.for([
        { case: 'reports no status', lines: ['nothing to do'] },
        { case: 'reports another extension installed', lines: ['STATUS Installed "other_tools"'] },
        { case: 'reports an error beside the status', lines: [INSTALLED, 'Error: add-on failed to register'] },
        { case: 'reports a fatal error beside the status', lines: [INSTALLED, 'FATAL_ERROR out of memory'] },
    ])('fails with the output of a Blender that exits 0 and $case', async ({ lines }, { installer }) => {
        installer.reporting(lines);

        await expect(installer.run()).rejects.toThrow(`marker_tools.zip: refused (${lines.join('\n')})`);
    });

    test('takes the binary option over BLENDER_BIN', async ({ workspace, installer }) => {
        installer.reporting(undefined, 'environment-blender');
        installer.reporting(undefined, 'option-blender');
        vi.stubEnv('BLENDER_BIN', 'environment-blender');

        await installer.run({ blenderBin: 'option-blender', __unparsed__: ['-e'] });

        const option = installer.received('option-blender');

        expect(option.slice(-2)).toStrictEqual(['-e', join(workspace.root, 'marker/marker_tools.zip')]);
        expect(existsSync(join(workspace.root, 'environment-blender.arguments'))).toBe(false);

        await installer.run();

        expect(installer.received('environment-blender')).toContain('user_default');
    });

    test.for(['-e', '--enable'])('passes one enable flag when the caller forwards %s', async (flag, { installer }) => {
        installer.reporting();

        await installer.run({ __unparsed__: [flag] });

        expect(installer.received().filter((word) => word === '-e' || word === '--enable')).toStrictEqual([flag]);
    });
});
