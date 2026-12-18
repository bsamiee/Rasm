import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import blender from '@rasm/nx-blender';
import { install } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import type { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}' };
const SYSTEMS: Record.ReadonlyRecord<string, string> = { darwin: 'macos', win32: 'windows' };
const HOST = `${SYSTEMS[platform] ?? platform}-${arch}`;
const FOREIGN = HOST === 'linux-x64' ? 'macos-arm64' : 'linux-x64';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:install', () => {
    it.for(['Installed', 'Reinstalled'])('installs and enables the matching host-platform archive in a single Blender call when blender reports STATUS %s', async (status, { workspace }) => {
        const log = join(workspace.root, 'blender-args.log');
        const calls = join(workspace.root, 'blender-calls.log');
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: [`printf 'call\\n' >> "${calls}"`, `printf '%s\\n' "$@" > "${log}"`, `printf 'STATUS ${status} "marker_tools"\\n'`].join('\n') });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${FOREIGN}", "${HOST}"]\n` });
        const archive = `.artifacts/blender/marker_tools/marker_tools-1.2.3-${HOST.replace('-', '_')}.zip`;
        await workspace.zip(`.artifacts/blender/marker_tools/marker_tools-1.2.3-${FOREIGN.replace('-', '_')}.zip`, { 'blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${FOREIGN}"]\n` });
        await workspace.zip(archive, { 'blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${HOST}"]\n` });
        const graph = await workspace.graph(blender, SETTINGS);

        const result = await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });

        expect(result).toStrictEqual({ success: true });
        expect(readFileSync(calls, 'utf-8').trim().split('\n')).toHaveLength(1);
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', join(workspace.root, archive)]);
    });

    it('prefers explicit blenderBin and falls back to BLENDER_BIN environment variable', async ({ workspace }) => {
        const envLog = join(workspace.root, 'env-bin.log');
        const optLog = join(workspace.root, 'opt-bin.log');
        Workspace.prependPath(join(workspace.root, '.bin'), { 'env-blender': `printf 'env' > "${envLog}"\nprintf 'STATUS Installed "marker_tools"\\n'`, 'opt-blender': `printf 'opt' > "${optLog}"\nprintf 'STATUS Installed "marker_tools"\\n'` });
        vi.stubEnv('BLENDER_BIN', 'env-blender');
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await workspace.zip('.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', { 'blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        const graph = await workspace.graph(blender, SETTINGS);

        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });
        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' }, { blenderBin: 'opt-blender' });

        expect(readFileSync(envLog, 'utf-8')).toBe('env');
        expect(readFileSync(optLog, 'utf-8')).toBe('opt');
    });

    it('refuses when blender exits 0 without reporting STATUS Installed or Reinstalled', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'echo "quiet noop"' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await workspace.zip('.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', { 'blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow(/marker_tools-1\.2\.3\.zip: refused \(quiet noop\)$/v);
    });

    it('refuses when only foreign-platform or wrong-version archives exist', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'exit 0' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["${FOREIGN}", "${HOST}"]\n` });
        await workspace.zip(`.artifacts/blender/marker_tools/marker_tools-1.2.3-${FOREIGN.replace('-', '_')}.zip`, { 'blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["${FOREIGN}"]\n` });
        await workspace.zip(`.artifacts/blender/marker_tools/marker_tools-1.2.2-${HOST.replace('-', '_')}.zip`, { 'blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.2"\nplatforms = ["${HOST}"]\n` });
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow('marker_tools:install: missing (built platform archive)');
    });
});
