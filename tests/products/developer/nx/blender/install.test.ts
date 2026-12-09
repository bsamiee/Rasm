import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import blender from '@rasm/nx-blender';
import { install } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    platform: 'darwin' as const,
    arch: 'arm64' as const,
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const packArchive = async (workspace: Workspace, archive: string, manifestText: string) => {
    const destination = join(workspace.root, archive);
    mkdirSync(dirname(destination), { recursive: true });
    const bytes = await Stream.fromIterable([Zip.file('blender_manifest.toml', new TextEncoder().encode(manifestText))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
    writeFileSync(destination, bytes);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:install', () => {
    it.for(['Installed', 'Reinstalled'])('installs the matching host-platform archive when blender reports STATUS %s', async (status, { workspace }) => {
        const log = join(workspace.root, 'blender-args.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            blender: `printf '%s\\n' "$@" > "${log}"\nprintf 'STATUS ${status} "marker_tools"\\n'`,
        });
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["linux-x64", "macos-arm64"]\n',
        });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3-linux_x64.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["linux-x64"]\n');
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3-macos_arm64.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["macos-arm64"]\n');
        const graph = await workspace.graph(blender, SETTINGS);

        const result = await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });

        expect(result).toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', join(workspace.root, '.artifacts/blender/marker_tools/marker_tools-1.2.3-macos_arm64.zip')]);
    });

    it('prefers explicit blenderBin and falls back to BLENDER_BIN environment variable', async ({ workspace }) => {
        const envLog = join(workspace.root, 'env-bin.log');
        const optLog = join(workspace.root, 'opt-bin.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            'env-blender': `printf 'env' > "${envLog}"\nprintf 'STATUS Installed "marker_tools"\\n'`,
            'opt-blender': `printf 'opt' > "${optLog}"\nprintf 'STATUS Installed "marker_tools"\\n'`,
        });
        vi.stubEnv('BLENDER_BIN', 'env-blender');
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n');
        const graph = await workspace.graph(blender, SETTINGS);

        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });
        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' }, { blenderBin: 'opt-blender' });

        expect(readFileSync(envLog, 'utf-8')).toBe('env');
        expect(readFileSync(optLog, 'utf-8')).toBe('opt');
    });

    it('refuses when blender exits 0 without reporting STATUS Installed or Reinstalled', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'echo "quiet noop"' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n');
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow(/marker_tools-1\.2\.3\.zip: refused \(quiet noop\)$/u);
    });

    it('refuses when only foreign-platform or wrong-version archives exist', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'exit 0' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["linux-x64", "macos-arm64"]\n' });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3-linux_x64.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["linux-x64"]\n');
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.2-macos_arm64.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.2"\nplatforms = ["macos-arm64"]\n');
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow('marker_tools:install: missing (built platform archive)');
    });
});
