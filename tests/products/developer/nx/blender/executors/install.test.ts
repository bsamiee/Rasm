import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import blender from '@rasm/nx-blender';
import { installExecutor } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';
import { hostPlatform } from '#/host-platform';

// --- [FIXTURES] ------------------------------------------------------------------------

const { host, other } = hostPlatform;
const ARCHIVE = 'marker/marker_tools-1.2.3.zip';
const INSTALLED = 'STATUS Installed "marker_tools"';

const manifest = (platforms: readonly string[], { version = '1.2.3', id = 'marker_tools' } = {}) => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\nplatforms = ${Formatter.formatJson(platforms)}\n`;

const test = Workspace.it.extend('installer', ({ workspace }) => {
    vi.stubEnv('BLENDER_BIN', undefined);
    workspace.install(import.meta.resolve('@rasm/nx-blender/package.json')).write({ '.gitignore': 'node_modules\n*.zip\n', 'marker/blender_manifest.toml': manifest([host, other]) });
    return {
        reporting: (lines: readonly string[] = [INSTALLED], binary = 'blender', exit = 0) => workspace.commands({ [binary]: [`printf '%s\\n' "$@" > '${join(workspace.root, `${binary}.arguments`)}'`, ...lines.map((line) => `printf '%s\\n' '${line}'`), `exit ${exit}`].join('\n') }),
        received: (binary = 'blender') =>
            readFileSync(join(workspace.root, `${binary}.arguments`), 'utf-8')
                .trim()
                .split('\n'),
        run: async (overrides?: object) => workspace.execute(installExecutor, { graph: await workspace.graph(blender), project: 'marker_tools', target: 'install' }, overrides),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('archive choice', () => {
    test.for(['Installed', 'Reinstalled'])('enables the archive built for the running system among those of several, once Blender reports it %s', async (status, { workspace, installer }) => {
        const archived = (platform: string) => `marker/marker_tools-1.2.3-${platform.replace('-', '_')}.zip`;
        await Promise.all([host, other].map((platform) => workspace.zip(archived(platform), { 'blender_manifest.toml': manifest([platform]) })));
        installer.reporting([`STATUS ${status} "marker_tools"`]);

        await installer.run();

        expect(installer.received()).toStrictEqual(['--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', join(workspace.root, archived(host))]);
    });

    test.for([
        { case: 'another platform', archive: manifest([other]) },
        { case: 'another version', archive: manifest([host], { version: '1.2.2' }) },
        { case: 'another extension', archive: manifest([host], { id: 'other_tools' }) },
    ])('refuses to install when the one archive holds $case', async ({ archive }, { workspace, installer }) => {
        await workspace.zip(ARCHIVE, { 'blender_manifest.toml': archive });
        installer.reporting();

        await expect(installer.run()).rejects.toThrow('marker_tools:install: missing (built platform archive)');
        expect(existsSync(join(workspace.root, 'blender.arguments'))).toBe(false);
    });
});

describe('Blender run', () => {
    test.beforeEach(async ({ workspace }) => {
        await workspace.zip(ARCHIVE, { 'blender_manifest.toml': manifest([host]) });
    });

    test.for([
        { case: 'reports no status', lines: ['nothing to do'] },
        { case: 'reports another extension installed', lines: ['STATUS Installed "other_tools"'] },
        { case: 'reports an error beside the status', lines: [INSTALLED, 'Error: add-on failed to register'] },
        { case: 'reports a fatal error beside the status', lines: [INSTALLED, 'FATAL_ERROR out of memory'] },
    ])('fails with the output of a Blender that exits 0 and $case', async ({ lines }, { installer }) => {
        installer.reporting(lines);

        await expect(installer.run()).rejects.toThrow(`marker_tools-1.2.3.zip: refused (${lines.join('\n')})`);
    });

    test.for([
        { case: 'reports its status', lines: [INSTALLED], exit: 0, installed: true },
        { case: 'reports no status', lines: ['nothing to do'], exit: 0, installed: false },
        { case: 'reports an error beside the status', lines: [INSTALLED, 'Error: add-on failed to register'], exit: 0, installed: false },
        { case: 'exits 3 after the status', lines: [INSTALLED], exit: 3, installed: false },
    ])('judges a Blender that $case in the line a caller runs as it does here: $installed', async ({ lines, exit, installed }, { workspace, installer }) => {
        installer.reporting(lines, undefined, exit);
        const [here] = await Promise.allSettled([installer.run()]);
        const commands = join(workspace.root, 'hand-back');
        vi.stubEnv('CALLER_PLATFORM', process.platform);
        vi.stubEnv('BOATPARTY_HAND_BACK', commands);
        await installer.run();
        workspace.commands({ boatparty: 'touch "$3"' }).committed();

        const { status, stdout } = spawnSync(...workspace.spawned('sh', [commands], { encoding: 'utf-8' }));

        expect({ here: here.status === 'fulfilled', caller: status === 0, said: stdout }).toStrictEqual({ here: installed, caller: installed, said: `${lines.join('\n')}\n` });
    });

    test('takes the binary option over BLENDER_BIN', async ({ workspace, installer }) => {
        installer.reporting(undefined, 'environment-blender');
        installer.reporting(undefined, 'option-blender');
        vi.stubEnv('BLENDER_BIN', 'environment-blender');

        await installer.run({ blenderBin: 'option-blender', __unparsed__: ['-e'] });

        const option = installer.received('option-blender');

        expect(option.slice(-2)).toStrictEqual(['-e', join(workspace.root, ARCHIVE)]);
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
